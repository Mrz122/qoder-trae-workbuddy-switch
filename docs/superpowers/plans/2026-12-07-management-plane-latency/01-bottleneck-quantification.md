# buddy-switch 管理面只读性能瓶颈量化报告

- 测量时间：2026-12-07 13:55–14:06（Asia/Shanghai, UTC+8）
- 被测对象：`http://127.0.0.1:57890`（管理面），进程 PID 21784，二进制 `D:\github\buddy-switch\bin\buddy-switch-cli-win32-x64.exe`，版本 v2026.12.20352，单进程；测量时 WorkingSet 22–47MB、累计 CPU 894.8s、17 线程
- 测量方式：低负载、串行（并发 1）为主，仅压制实验用并发 4；未重启/停止服务、未改配置、未写仓库代码、未发起任何上游模型调用
- 原始采样：`perf/raw/`（CSV 与复现脚本）；本报告所有数字均可回溯到对应 CSV

---

## 1. 结论摘要

**57890 的秒级长尾主要卡在管理面 `/api/status` 链路：该 async handler 内直接做了阻塞式子进程探测（1 次 Windows PowerShell + 2 次 `tasklist`），且检测结果缓存 TTL（3s）短于探测本身耗时，缓存基本不命中；阻塞调用跑在与静态资源、其他接口共享的 tokio 运行时上，压制实验证明轻量的 `/` 请求在 status 负载期间被连带抬到 2.5–5.3s（队头阻塞）。**

最该先动的 3 件事：

1. **去掉 `/api/status` 链路里的 PowerShell 子进程探测**（exe 路径解析每次起一次 PS，本机 P50 ≈ 1.35s）；exe 路径已有持久化缓存，应先查缓存再兜底探测（`crates/buddy-switch-core/src/modules/process.rs:900-918`）。
2. **进程判活从 `tasklist` 子进程换成原生 ToolHelp 快照**（代码里已有现成原生快照实现 `process.rs:373-412` / `482-490`），去掉每次 2 次 `tasklist`  spawn（合计约 0.5s）。
3. **把阻塞操作移出 async worker（`spawn_blocking`）并修正缓存 TTL**：当前 `std::sync::Mutex` 跨阻塞段持有（`api.rs:59-67`），并发时 status 请求串行化，P95 被放大到 11.9s。

次要结论：`/api/sessions` 148–224ms 主要花在每次打开 SQLite + `projects/` 目录枚举（58 条会话、111 个子目录、287 个 jsonl），接口本身无逐会话 N+1 读文件；网关中继本地状态维护（50–60 条、27.6–63.3MB）在持全局锁期间有全表扫描驱逐与 transcript 深拷贝，量级需进一步 instrumentation；上游模型首 token 时间本次**未测**。

---

## 2. 测量环境与方法

### 2.1 环境

| 项 | 值 |
|---|---|
| 操作系统 | Windows（本机，16 逻辑处理器） |
| 被测服务 | 127.0.0.1:57890（管理面）；网关监听 57891/57892/57894/57895，与管理面同进程、同 tokio 运行时启动（`crates/buddy-switch-server/src/main.rs:563-631`） |
| 运行时形态 | `#[tokio::main]` 默认多线程运行时，源码未覆盖 `worker_threads`（`main.rs:483-484`）；按 tokio 默认 worker 数 = 可用并行度（本机 16） |
| 对照说明 | 另一路并行测量 57913 工作台，本报告未触碰其接口 |

### 2.2 方法与口径

- **客户端两种方式对照**：.NET `System.Net.Http.HttpClient`（复用连接、KeepAlive、禁代理）为主；`Invoke-WebRequest`（IWR）为对照，用以估算客户端开销量级。
- **样本标注**：每条结论标注样本数、冷/热态、并发度。热态 = 首击预热后采样；冷态单独标注。
- **耗时口径**：wall-clock，客户端发出请求到收到完整响应体。
- **子进程基准**：直接在本机用 `& tasklist` / `& powershell` 复测各探测命令的 spawn + 等待退出耗时，多轮取 min/P50/max。
- **估算标注**：无法直接测量、由代码路径与代理观测推算的部分，均显式标注「估算」。
- **未做事项**：未调用上游模型；未做高并发压测；未修改 `D:\github\buddy-switch` 下任何文件。

### 2.3 客户端开销量级（对照实测）

端点 `/api/accounts?region=cn`，热态、并发 1：

| 客户端 | 6 次样本 (ms) | 热态典型值 |
|---|---|---|
| HttpClient 复用连接 | 20.1（首击冷连接）, 2.1, 1.3, 1.2, 1.8, 1.5 | 1.2–2.1ms |
| Invoke-WebRequest | 76（首击）, 4.3, 3.3, 3.2, 3.9, 3.0 | 3.0–4.3ms |

- IWR 相对 HttpClient 的额外开销约 **1.5–2.5ms/请求**（热态）；冷连接首击两者都偏高（20ms / 76ms）。本报告接口耗时以 HttpClient 数据为准，IWR 仅作对照。

---

## 3. 实测数据表

### 3.1 管理面端点采样（HttpClient，热态，并发 1，n=8；来源 `http_samples.csv`）

| 端点 | 状态 | 响应字节 | min (ms) | P50 (ms) | max (ms) | 备注 |
|---|---|---|---|---|---|---|
| `GET /` | 200 | 459 | 0.24 | ~0.3 | 102.7 | 首击预热后 102.7ms，其余 <1.1ms；纯内存 RustEmbed 查表（`api.rs:6322-6353`） |
| `GET /api/status?region=cn` | 200 | 344 | 2739.6 | ~3338 | 4058.3 | **唯一秒级接口**，8 次全部 2.7–4.1s |
| `GET /api/sessions?region=cn` | 200 | 10856 | 148.0 | ~177 | 224.1 | 响应 `source=db`，58 条会话 |
| `GET /api/accounts?region=cn` | 200 | 865 | 0.99 | 1.2 | 1.8 | 账号库 JSON 读 + 序列化 |
| `GET /api/account/token-today?region=cn` | 200 | 423 | 3.74 | 4.3 | 5.2 | |
| `GET /api/account/token-trend?region=cn` | 200 | 669 | 0.95 | 1.0 | 1.2 | |
| `GET /api/account/usage-dim?region=cn` | 2579 | 0.64 | 0.8 | 0.9 | |
| `GET /api/backup/auto/list` | 200 | 598 | 2.01 | 2.2 | 2.3 | |
| `GET /api/logs/runtime` | 200 | 14076 | 3.0 | 3.8 | 16.0 | 首击 47ms 后稳定 3–16ms |
| `GET /api/accounts/list` | 400 | 257 | 0.20 | 0.2 | 12.1 | 缺 scope，fail-closed，非缺陷 |
| `GET /api/vscode-sessions` | 400 | 49 | 0.17 | 0.21 | 0.26 | 缺 scope，fail-closed |
| `GET /api/accounts/trash` | 400 | 257 | 0.21 | 0.24 | 0.27 | 缺 scope，fail-closed |

### 3.2 阻塞定位实验（来源 `expA/expB/expC` CSV）

**实验 A：空载基线，串行 100 次 `GET /`**（`expA_baseline_root.csv`）

| 指标 | 值 |
|---|---|
| n | 100 |
| P50 | 0.28ms |
| P95 | 232.5ms |
| max | 277.2ms |
| >500ms 占比 | 0/100 |
| >2s 占比 | 0/100 |

空载时 `/` 无秒级长尾；P95 前的少量百毫秒样本集中在一个约 2s 的窗口内（13:55:25.1–27.1），属一次性抖动，未复现 >500ms。

**实验 B：压制 —— 并发 4 打 `/api/status`，主线程每 300ms 打一次 `/`，持续 24s**

- 被压制的 `/`（`expB_root_under_status_load.csv`，n=6）：P50 **3737.8ms**，P95 **4890.8ms**，max **5287.4ms**（2469.97 / 5287.41 / 3737.78 / 4890.78 / 3507.64 / 4357.42）。
- 并发 status 自身（4 个 job 合计 n=40，`expB_status_job1-4.csv`）：P50 **6677.5ms**，P95 **11887.8ms**，max **11949.2ms**。

对照实验 A：空载 `/` P95 232ms；status 负载期间 `/` P50 即 3.7s。**轻量静态请求被 status 链路连带阻塞 ⇒ 存在共享运行时/共享锁上的队头阻塞，而非磁盘或响应体大小问题。**

**实验 C：反向 —— 并发 4 打轻量 `/`，单次 `/api/status`**（`expC_status_under_root_load.csv`，n=3 轮）

| 轮次 | status 耗时 (ms) |
|---|---|
| 1 | 7342.95 |
| 2 | 5212.39 |
| 3 | 4056.50 |

轻量并发对 status 有抬升（单发热态 2.7–4.1s → 4.1–7.3s），但远不如 B 方向剧烈；双向都有相互影响，说明运行时内存在阻塞任务之间互相挤压。

### 3.3 本机子进程/枚举耗时基准（来源 `expD2_subprocess_bench.csv`，多轮实测）

| 探测动作 | n | min (ms) | P50 (ms) | max (ms) | 代码对应 |
|---|---|---|---|---|---|
| PowerShell 空启动（`-NoProfile -NonInteractive -Command exit`） | 4 | 1080.5 | 1228.7 | 1307.4 | PS 冷启动基线 |
| PS 运行进程脚本（`Get-Process -Name 'WorkBuddy','CodeBuddy' …`，与判活同款） | 4 | 1292.8 | 1352.6 | 1431.6 | `process.rs:809-826`（经 `ps_output` `process.rs:658-665` 起 `powershell`） |
| PS 注册表探测脚本（Uninstall + App Paths 全量枚举） | 2 | 2177.7 | 2620.8 | 2620.8 | `process.rs:876-892` |
| `tasklist /FI "IMAGENAME eq WorkBuddy.exe" /FO CSV /NH` | 6 | 238.1 | 243.3 | 275.2 | `process.rs:674-679` |
| `tasklist /FI "IMAGENAME eq CodeBuddy.exe" /FO CSV /NH` | 6 | 245.7 | 275.9 | 301.9 | 同上 |
| `tasklist /FO CSV /NH`（全量） | 4 | 799.4 | 989.2 | 997.3 | `process.rs:712-722`（仅关闭客户端轮询路径用，不在 status 链路） |
| 原生 ToolHelp 枚举（`Get-Process` 代理，375 个进程） | 6 | 7.3 | ~7.6 | 13.1 | 对照：原生快照代价为毫秒级 |
| CIM `Win32_Process` | 1 | — | 399.3 | — | 对照：WMI/CIM 代价高 |

> 注：全量 `tasklist` 在另一轮 12 次采样中 P50 5176ms、max 6662ms（`expD_tasklist.csv`），方差极大，受系统瞬时负载影响；过滤型 `tasklist` 两轮分别为 63ms 与 238–302ms，同样存在冷/热态波动。

---

## 4. 延迟分解（三类分开，不混算）

### 4.1 第一类：前端首屏与列表接口（管理面本地开销）

#### 4.1.1 `/api/status` 解剖（核心瓶颈）

**调用链**（`api.rs:1051-1085` `api_status`）：

1. `auth_file::read_auth_file_checked_for(region)` —— 读认证文件 JSON（`api.rs:1055`）。
2. `account::current_nickname_for(region, &acct)` —— 昵称回落链：认证字段 → 客户端快照 JSON → 账号库 JSON（`api.rs:1071`，`account.rs:244-260`）。
3. `cached_workbuddy_running(region)` —— 进程判活（`api.rs:1076`）。
4. `region_installed(region)` —— 应用安装判定（`api.rs:1082` → `api.rs:1034-1036`）。

**(a) 进程枚举次数确认**

- 一次 status 调用中判活只触发 **1 次** `cached_workbuddy_running`，无 region 循环、未被调用两次（`api.rs:1076` 单点）。
- 进入 `process::is_workbuddy_running_for(region)`（`process.rs:1536-1548`）后，CN region 的映像名表为 `["WorkBuddy","CodeBuddy"]`（`process.rs:67`），**每个映像名起一次过滤型 `tasklist` 子进程**（`process.rs:687-689` → `674-679`），即 **2 次 tasklist**；每次 tasklist 后再各做一次原生 ToolHelp 线程数快照（`process.rs:471-474` → `424-431`，原生、毫秒级）。
- `region_installed` → `workbuddy_app_path_for`（`auth_file.rs:84-106`）→ `windows_workbuddy_exe_path_for`（`process.rs:900-918`）：**每次调用先起一次 PowerShell 跑 `Get-Process` 取运行中 exe 路径**（`process.rs:901` → `809-826` → `658-665`）；只有该步落空才读持久化 exe 缓存（`process.rs:906-911`），再落空才起注册表 PS（`process.rs:913-918`）。
- 本机 exe 缓存有效（`~/.buddy-switch/workbuddy_exe.json` → `D:\workbuddy\WorkBuddy.exe` 存在），故实测链路为 **1 次 PS（运行进程）+ 2 次 tasklist**；缓存失效场景会再叠 1 次注册表 PS（2.2–2.6s/次，见 3.3）。

**(b) 阻塞调用 + 跨阻塞段持锁确认**

- `cached_workbuddy_running` 使用 `std::sync::Mutex`（`api.rs:54`）：先 `lock()`（`api.rs:59`），在**锁持有期间**调用 `process::is_workbuddy_running_for(region)` 完成子进程 spawn + 轮询等待（`api.rs:65`；子进程等待循环 `process.rs:152-168`，50ms 轮询 + `child.wait()`，阻塞当前线程）。锁在函数返回时才释放。
- 该 handler 是 `async fn`，但上述同步阻塞调用**未包 `tokio::task::spawn_blocking`**；对照同文件其他重命令处理器（如 `api.rs:2629`、`2706`）都显式 `spawn_blocking`，status/sessions 链路遗漏了这层隔离。
- 并发语义：多个 status 请求在这把 `RUNNING_CACHE` 锁上串行排队；阻塞期间占用 tokio worker。实验 B 中并发 4 的 status P95 11.9s ≈ 单请求耗时的 3–4 倍，符合串行化叠加特征。

**(c) 3s TTL 缓存与前端轮询节奏**

- 缓存 TTL 3s（`api.rs:61`）；前端总览轮询间隔常量 `wU = 50s + 10s = 60s`（构建产物 `assets/index-CmSXSwiF.js`，`setInterval(()=>{h(),w()},wU)`）。
- 判活探测本身耗时约 2–3s（见 3.3 与 4.1.3 估算），**探测时长已接近/超过 TTL**；两次轮询间隔 60s 远超 TTL ⇒ 缓存几乎只在 3s 窗口内的重复触发（如重复挂载、在飞前去重 `Cf`  memo）时命中，实际轮询场景基本每次 miss。单槽缓存按 region 记录，CN/Global 互相挤出（`api.rs:59-67`）。

**(d) 单次 status 耗时分解（估算 + 实测混合）**

| 段 | 耗时估计 | 依据 |
|---|---|---|
| PS 运行进程探测（1 次） | ~1.35s（P50，实测区间 1.29–1.43s） | 3.3 `ps_running_proc` |
| 2 次过滤 tasklist | ~0.5s（2×0.25s，实测区间 0.24–0.30s/次） | 3.3 `tasklist_filtered_*` |
| 原生 ToolHelp 线程快照 ×2 | 估算 <20ms | 3.3 `Get-Process` 代理 7–13ms/全量枚举 |
| 认证文件 / 快照 / 账号库 JSON 读与解析 | 估算个位数 ms | 账号库 21.5KB；代码路径 `account.rs:70-71`、`214` |
| 子进程启动方差 + 运行时调度/锁等待残差 | 估算 0.3–1.2s | 观测 2.7–4.1s 减去上述可测段；**缺进程内 instrumentation，属估算** |

#### 4.1.2 `/api/sessions` 解剖（148–224ms）

**调用链**（`api.rs:2655-2673` → `session::list_sessions_with_fallback_for` `session.rs:349-376` → `list_sessions_for_user_for` `session.rs:214-258`）：

- 每次请求：只读打开 `workbuddy.db`（`session.rs:55-63`，busy_timeout 5s）→ `sqlite_master` 表存在性检查 → 2 次 `PRAGMA table_info` 列检查 → 两段 SQL（STRICT 归属 + WIDENED 空归属）查询 → 内存合并去重（`session.rs:243-255`，逐行 `any` 比对）→ 按 `updatedAt` 倒序排序。
- `hasHistory` 不逐会话读文件：`projects/` 两层目录只扫一次建 HashMap 索引（`session.rs:238` → `425-468`），行内仅字典查询（`session.rs:321`），**不存在逐会话 N+1 读正文**。
- 本机目录规模：`projects/` 111 个子目录、287 个 jsonl（正文 880.6MB，目录合计 1.18GB）；DB 2.2MB（`workbuddy.db-wal` 0）。
- 目录枚举代理实测：PowerShell 递归枚举 287 个 jsonl 需 350–372ms（PS cmdlet 开销偏高，Rust `read_dir` 直接 syscall 应更低，**此处为估算上界**）。

**耗时分解（估算）**：

| 段 | 估计占比/量级 | 依据 |
|---|---|---|
| SQLite 打开 + 元数据检查 + 两段查询 | 估算几十 ms | DB 2.2MB、58 行；无锁竞争观测 |
| `projects/` 索引枚举（111 目录 + 287 文件 stat） | 估算为主要可变项；代理 350–372ms（PS 高估） | 目录规模实测 + 代理基准 |
| 58 行 JSON 序列化 | 估算 <10ms | 响应 9.7–10.8KB |
| 备注 | handler 同样在 async 内直接跑同步 core 调用，未 `spawn_blocking`（`api.rs:2661-2668`） | 对照 `api.rs:2629` |

#### 4.1.3 其他首屏/列表接口

- `/api/accounts`、token-trend、usage-dim、backup/list、logs/runtime 热态均 ≤6ms（3.1 表），本地开销可忽略；`/api/logs/runtime` 响应 14KB，序列化未构成瓶颈。
- 静态资源 `/` 本身 0.24–1.1ms（热态），首屏慢**不是**前端打包体积或静态文件读取导致（对照 57913 同字节数 3–4ms）。

### 4.2 第二类：网关中继本地开销（排队 / 序列化 / 状态维护）

> 说明：本次未构造真实中继流量；以下结论来自代码走读 + 既有日志统计。日志无单次耗时埋点，凡涉及单次 CPU/锁持有时长均标注为估算。

**状态维护触发位置**：

- 中继请求前置：`prepare_request_with_state`（`protocol/responses.rs:784-882`；路由调用点 `routes/responses.rs:142`、`qoder/routes.rs:386`、`trae/routes.rs:811`）。
- 中继响应落库：`remember_response_state`（`responses.rs:885-1012`；路由调用点 `routes/responses.rs:434`、`qoder/routes.rs:1600`、`trae/routes.rs:969`）。
- **触发频率 = 每中继轮次一次**，不是后台定时器；日志中无法换算 wall-clock 频率（见 4.4 与第 6 节）。

**日志规模统计**（`maintenance_parsed.csv`，93 条维护记录，跨多次进程启动）：

| 维度 | 值 |
|---|---|
| 驱逐原因分布 | `session_quota` 56 条、`api_key_quota` 36 条、`idle_expiration` 1 条 |
| 驻留 entries | 14–85 条 |
| 驻留 estimated_bytes | 27.6–63.3MB |
| 累计驱逐 `cumulative_evictions` | 160+（末次记录 160） |
| 单条驱逐释放 | 中位约 0.52MB，观测区间 0–3.3MB/条 |
| `rejected_total`（entry 过大拒存） | 0 |

**复杂度与锁评估**（`responses.rs`）：

- 全局存储：`OnceLock<Mutex<HashMap<Key, Entry>>>`，进程级 `std::sync::Mutex`（`responses.rs:650-655`），所有中继轮次共享。
- 淘汰算法：
  - `remove_oldest_matching` 每次对 HashMap **全表扫描** + `min_by_key` 找最旧（`responses.rs:685-695`）。
  - session 配额循环：逐条驱逐，每条一次全表扫描（`responses.rs:946-957`）；scope 配额循环同构（`964-974`）；global 预算循环每条驱逐先重建一次 scope 字节聚合 Map（`987-991`）再全表扫描（`999-1003`）。
  - 复杂度：k 次驱逐 ≈ O(k·n) 次元数据扫描；n=50–60 时扫描绝对代价不大，但**锁持有期间**伴随数据拷贝。
- 拷贝/序列化点：
  - 读路径命中后在锁内 `entry.transcript.clone()` 深拷贝整段会话 transcript（`responses.rs:836`）；单条 transcript 估算 1–3MB（按驻留 60MB/50–60 条）。
  - 写路径：`transcript.to_vec()` + 输出逐条 `extend` 克隆（`894-895`）；逐条 `serde_json::to_vec` 估算字节数（`901-904`）；入库再 `transcript.clone()`（`918`）。
- 判断：entries 50–60 / 60–65MB 与逐条驱逐组合，**不构成 O(n²) 量级的扫描爆炸**（n 小）；主要风险是持锁期间的大对象深拷贝/序列化造成的 CPU 峰值与锁等待，单次耗时本次未实测（估算几十–几百 ms 量级，需 instrumentation 确认）。

### 4.3 第三类：上游模型首 token 时间（TTFT）

- **本次未测量，也未发起任何上游请求**（含不计费探针）。
- 现有日志/代码埋点中未见可直接推断 TTFT 的字段；中继排队、状态维护、上游网络与首 token 三者在真实链路里叠加，需用户授权后另测（建议对照：直连上游 vs 经网关，同模型同提示词）。
- 本报告不对 TTFT 下任何量级结论。

### 4.4 日志时间相关性核对

- `D:\github\buddy-switch\buddy-switch.log` 由 `eprintln!` 直写，**行内无时间戳**；带时间戳的 `runtime-YYYY-MM-DD.log` 目录下最新文件为 2026-12-04（`~/.buddy-switch/logs/`），本次运行未落新分片。
- 因此**无法**把实测中 >1s 的尖峰与 `state maintenance` 行做 wall-clock 对齐；「尖峰由状态维护周期触发」这一假设本次既不能证实也不能证伪，列入第 6 节。

---

## 5. 优化候选清单

| 编号 | 问题 | 证据（file:line / 实测数字） | 预期收益量级 | 改造工作量 | 风险 | 回滚方式 |
|---|---|---|---|---|---|---|
| O1 | status 链路每次起 PowerShell 解析运行中 exe 路径（本机 P50 1.35s，区间 1.29–1.43s）；持久化缓存被排在 PS 探测之后 | `process.rs:900-918`（901 先 PS、906 才读缓存）；`809-826`、`658-665`；实测 3.3 | status 单次 **-1.0~1.5s** | M | 安装路径兜底识别可能变弱；缓存失效时需人工兜底 | 还原 `windows_workbuddy_exe_path_for` 原顺序即可 |
| O2 | 判活每映像名起一次 `tasklist` 子进程（CN 2 次，合计 ~0.5s）；仓库已有原生 ToolHelp 快照实现可复用 | `process.rs:674-679`、`687-689`；现成原生快照 `373-412`、`482-490`；实测过滤 tasklist 0.24–0.30s/次 vs 原生枚举 7–13ms | status 单次 **-0.3~0.5s**；消除子进程闪窗/创建开销 | S–M | 线程数判据需保持与原 tasklist 路径一致（0 线程残留过滤） | 切回 tasklist 分支 |
| O3 | 阻塞式子进程等待在 async worker 内执行，未 `spawn_blocking`；`std::sync::Mutex` 跨阻塞段持有，并发 status 串行化（实验 B：并发 4 P95 11.9s） | `api.rs:54`、`59-67`；`process.rs:152-168`；对照隔离写法 `api.rs:2629`、`2706` | 并发下 status P95 不再随并发数线性放大；消除对 `/` 等轻量端点的连带阻塞 | S | 判活结果新鲜度不变；需注意锁粒度不要扩大 | 移除 `spawn_blocking` 包装 |
| O4 | 判活缓存 TTL(3s) 短于探测时长，前端 60s 轮询下缓存基本不命中；单槽跨 region 互挤 | `api.rs:59-67`；前端轮询 60s（bundle `wU=60000`） | 重复触发直接命中缓存，省去重复探测；收益取决于轮询频率 | S | 状态新鲜度略降（可接受范围内调大 TTL，如 10–30s） | 还原 TTL 常量 |
| O5 | `/api/sessions` 每次打开 DB + 全量枚举 `projects/`（111 目录/287 文件）；async 内同步执行无隔离 | `session.rs:214-258`、`238`、`425-468`；`api.rs:2661-2668`；目录规模实测 | 列表 P50 180ms → 估算几十 ms（需复测确认） | M | 会话数据新鲜度；索引失效兜底要保留 | 还原调用方式 |
| O6 | 网关状态存储持全局锁期间深拷贝 transcript、逐条全表扫描驱逐；大对象 clone/序列化在锁内 | `responses.rs:650-655`、`685-695`、`836`、`894-918`、`946-1006` | 中继尾锁 CPU 峰值下降；具体量级未实测（估算几十–几百 ms/次） | M–L | 会话续接状态一致性要求高，改动需补单测 | 还原存储与驱逐实现 |
| O7 | at-rest 取钥失败（probe-failed）不进负缓存，中继 Current/Sequential 策略每请求重试 Electron 探针子进程（超时上限 15s） | `at_rest.rs:505-525`（516-523 仅缓存 Ok/ClientMissing）；探针 `370-468`、`66`；调用点 `account_strategy.rs:106` | 消除中继路径上的隐性重复子进程开销；失败恢复变慢可控 | S | 临时抖动恢复需等负缓存 TTL 到期 | 去掉负缓存写入 |
| O8 | 后台循环（备份、用量记录等）在 async 任务内直接跑同步 IO/文件操作，可能与请求任务争抢运行时 | `main.rs:290-301`（auto_backup）、`327-331`（usage record）；需逐个核是否阻塞 | 减少空载百毫秒级抖动；量级未实测 | S–M | 低风险 | 还原调用包裹 |

---

## 6. 不确定项与待验证假设

1. **status 观测耗时与可测子进程段之间的残差归属**：实测 2.7–4.1s，PS+tasklist 基准合计约 1.9–2.0s，残差 0.3–1.2s 缺进程内分段计时（未加 instrumentation）；不能排除认证文件/账号库读取或调度排队的额外贡献。
2. **`/` 被连带阻塞的具体共享点**：实验 B 已证明跨端点队头阻塞存在；但 16 个 tokio worker 下，单个阻塞任务理论上不应拖死静态响应，逐锁定位需要抓线程栈 / tokio 控制台诊断，本次低负载实验未做到。可能的候选：运行时 worker 被阻塞任务占满、进程级 stdout/日志写锁、或其他全局 `std::sync::Mutex`，需进一步验证。
3. **状态维护单次 CPU/锁耗时**：日志只有规模字段、无耗时埋点；4.2 中「几十–几百 ms 峰值」为估算，未实测。entries 50–60、60–65MB 驻留对内存分配/GC 的压力同样未量化。
4. **维护动作与请求尖峰的时间相关性**：日志无时间戳，本次无法对齐；不能证实/证伪「中继状态维护周期性拖慢管理面」。
5. **全量 `tasklist` 耗时方差**：两轮采样 0.8–1.0s 与 4.3–6.7s 差异巨大，与系统瞬时负载（本机多组 Electron 进程高 CPU）相关；过滤型 tasklist 也有 63ms vs 238–302ms 的冷/热差，复现时需注明轮次。
6. **前端轮询节奏**：60s 间隔由构建产物常量反推，未在浏览器 Network 面板实测核对；sessions 页是否有独立自动刷新周期未逐项确认。
7. **上游 TTFT**：完全未测；中继本地开销与上游网络/首 token 尚未分离，需授权后另测。
8. **Global region 链路未实测**：本机 `.workbuddy-ai` 目录不存在；Global 判活为 4 个映像名（`process.rs:68`），tasklist 次数与 PS 开销按代码推断，未在本机跑过。
