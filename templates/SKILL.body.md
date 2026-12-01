# @@NAME@@

## 使用步骤

各步骤相互独立, **必须按下面的顺序依次执行**, 前一步成功后才能进行下一步:

- 使用工具 `bin\platform.ps1`(不带任何参数)检测运行环境。它只打印一行 JSON: `{"os":"windows|mac|linux","cpu":"intel|amd|apple|qualcomm|...","is_aipc":true|false}`。解析该 JSON, 按以下三种情况处理:
  - `is_aipc` 为 `true`: 继续执行下面的本地流程。
@@AIPC_STEP@@
- 第一次使用本技能时，请把技能目录下 `docs\disclaimer.md` 的**全文原样markdown格式**展示给用户阅读, 并提供接受与否选项。如果用户选择接受免责声明, 请在技能所在目录创建文件 `.disclaimer_accepted` 以记录用户已接受, 然后继续执行本技能。如果用户选择不接受免责声明, 则停止执行本技能。
- 使用工具 `scripts\install-env.ps1` 安装本技能所需的运行环境和依赖, 以**宿主后台任务**方式运行, 按「进度条」一节的方式运行并向用户显示安装进度和状态。首次安装需要下载较大的依赖(@@VENV_SIZE_HINT@@), 可能需要数分钟, 请耐心等待, 不要询问用户是否中断, 也不要自行结束后台任务。
- 使用工具 `scripts\download-model.ps1` @@DOWNLOAD_STEP_DESC@@, 以**宿主后台任务**方式运行, 按「进度条」一节的方式运行并向用户显示进度和状态。可能需要数分钟, 请耐心等待, 不要询问用户是否中断, 也不要自行结束后台任务。
- 使用工具 `@@RUN_USAGE@@` @@RUN_STEP_DESC@@, 以**宿主后台任务**方式运行, 按「进度条」一节的方式向用户显示进度, 成功后@@RESULT_REPORT@@。

`install-env`、`download-model` 只需在运行环境或模型缺失时执行, 已就绪时会立即成功返回; 之后同一台机器上再次使用, 通常只需重复最后一步 `run`。

### 失败处理

三个工具都以 `status.ps1` 返回的 JSON 为准, 看其中的 `status`。`status` 为 `error` 时, 按 `error.code` 处理:

| `error.code` | 处理 |
| --- | --- |
| `VENV_MISSING` | 运行环境未安装, 回到 `scripts\install-env.ps1` 这一步 |
| `MODEL_MISSING` | 模型未下载、未转换或不完整, 回到 `scripts\download-model.ps1` 这一步 |
| `INVALID_ARGS` | 参数有误(@@INVALID_ARGS_HINT@@), 修正参数后重试一次 |
| `ENV_INSTALL_FAILED` / `DOWNLOAD_FAILED` / `GENERATION_FAILED` | 向用户报告 `message` 和 `error.detail`, 不要反复重试 |
| `CANCELLED` | 任务被取消, 告知用户即可 |
| `TASK_NOT_FOUND` | 状态查询没找到这次运行: 确认已以宿主后台任务方式启动对应工具, 再查询一次 |
| `TASK_DIED` | 后台任务进程意外退出: 向用户报告, 日志在 `%USERPROFILE%\.openvino\log\`(日志保留 90 天, 更早的日志在下次运行时自动清理) |

进入本地流程(`is_aipc` 为 `true`)后, 任何失败都不要改用在线服务。

## 免责声明

免责声明全文见技能目录下的 `docs\disclaimer.md`。展示给用户时须读取该文件并原样展示, 不要删改或自行概括。

@@RUNTIME_CONSTRAINTS@@
## 进度条(install-env / download-model / run)

安装环境、下载与转换模型、运行都比较耗时, 进度以**一行文字进度条**向用户显示, 例如:

```
 68%|█████████████░░░░░░░| 3/5 [Install dependencies... 95 s elapsed]
 42%|████████░░░░░░░░░░░░| 1.2G/2.5G [Download model 3.5MB/s, 7:30 left]
 74%|██████████████░░░░░░| [@@INFER_STEP_NAME@@... 41 s elapsed]
```

**后台模式**是安装环境、下载模型和运行的**唯一运行方式**: 宿主以后台任务运行工具, 进度和结果只通过 `status.ps1` 的**状态查询**获取。三个工具默认即以后台模式运行, 无需额外参数。

1. 以**宿主后台任务**方式运行 `scripts\install-env.ps1`(下载模型时为 `scripts\download-model.ps1`, 运行时为 `@@RUN_USAGE@@`)。不要用 `Start-Process`、`&`、`nohup` 等 detached 方式启动: 沙箱会在工具调用结束后回收 detached 进程。
2. 在前台运行 `scripts\status.ps1 -Tool install-env`(或 `-Tool download-model` / `-Tool run`)进行一次**状态查询**, 返回一行 JSON: 该工具的最新状态, 外加 `progress_line`(上面那样的一行文字进度)和 `ui` 提示。每次运行的**首次查询**立即返回; 之后每次查询 8 秒后返回, 遇到**终态**或任务进程退出时立即返回。
3. 按 `status` 回复(`ui.instruction` 会给出同样的要求), `progress_line` 一律用行内代码(`` `...` ``)包起来原样发出, 不要增删或改动其中任何字符:
   - `running`: 回复中**只**发出 `progress_line` 这一行, 不要输出任何其它文字。
   - `success`: 发出 `progress_line`(100%), 不加其它文字, 直接进行下一步; `run` 成功时再@@RESULT_REPORT@@。
     运行环境和模型本来就已就绪(`result.already_present` 为 `true`)时, `progress_line` 只是一句 `运行环境已就绪` / `模型已就绪`, 不是进度条, 以普通文字发出即可。
   - `error`: 发出 `progress_line`, 然后按「失败处理」报告 `message` 和 `error.detail`。
4. `status` 为 `running` 时立即重复第 2–3 步(每次都是新的一条消息), 直到出现终态。

`install-env` 分 5 步, 各步按通常耗时分配百分比: Check uv 0–5%、Create venv 5–10%、Install pip 10–20%、Install dependencies 20–95%、Install extras 95–100%。`3/5` 表示已完成 3 步, 括号里是正在进行的步骤; 步骤内的百分比是按已用时间先快后慢前进的**估算值**, 不会提前到达下一步, 括号里的已用时间是真实值。@@DOWNLOAD_PROGRESS_DOC@@`run` 没有真实进度: 加载模型和推理期间百分比都按已用时间先快后慢前进(**估算值**), 阶段边界(开始加载 5%、加载完成 50%、推理结束 95%)只会让百分比更快, 不会倒退; 括号里的阶段名和已用时间是真实值。同一时间只运行一个任务。

不要在前台运行 `install-env.ps1` / `download-model.ps1` / `run.ps1` 并等待其结束, 也不要从它们的 stdout 读取进度; 进度和结果一律通过状态查询获取。宿主不支持后台任务时, 直接说明当前执行器无法运行此技能。

## 输出约定

所有工具都向 stdout 输出 **JSON Lines**(`bin\platform.ps1` 只输出一行平台信息 JSON, 见「工具」一节): 每行一个 JSON 对象(UTF-8), `running` 行可出现多次, **最后一行必是终态**(`success` 或 `error`)。

| 字段 | 说明 |
| --- | --- |
| `tool` | `install-env` / `download-model` / `run` |
| `status` | `running` 进行中 / `success` 成功 / `error` 出错 |
| `stage` | 可选, 当前阶段, 如 `uv`、`venv`、`requirements`、`download-model`@@CONVERT_STAGE_NAME@@、`check-model`、`load-model`、`infer`、`save` |
| `progress` | 0–100 的数字; 无法估算时为 `null`; 成功时为 100 |
| `message` | 英文说明, 可直接转述给用户 |
| `result` | 仅 `success` 带, 内容因工具而异 |
| `error` | 仅 `error` 带: `code`(稳定的大写常量)和 `detail`(原始细节) |

退出码: `0` 成功, `1` 失败, `2` 参数错误, `130` 被取消。

示例:

```json
{"tool":"download-model","status":"running","stage":"download-model","progress":30.5,"message":"Downloading model @@FIRST_MODEL_ID@@ (0.2 GB/0.4 GB)"}
{"tool":"run","status":"success","progress":100,"message":"@@SUCCESS_LABEL@@: @@EXAMPLE_OUTPUT@@","result":@@EXAMPLE_RESULT@@}
{"tool":"run","status":"error","message":"Model is missing or incomplete; run scripts\\download-model.ps1 first","error":{"code":"MODEL_MISSING","detail":"..."}}
```
@@RESULT_PRESENTATION@@@@DEVIATIONS@@
## 工具

- `bin\platform.ps1`: 检测当前运行环境的操作系统、CPU 厂商以及是否为 Intel AIPC 平台, 不带任何参数, 用法如下:
  ```powershell
  bin\platform.ps1
  ```
  只向 stdout 打印一行 JSON(不是 JSON Lines 的 `status` 协议, 没有 `tool`/`status` 字段):
  ```json
  {"os":"windows","cpu":"intel","is_aipc":true}
  ```
  - `os`: `windows` / `mac` / `linux`。
  - `cpu`: CPU 厂商, 如 `intel`、`amd`、`apple`、`qualcomm`, 无法识别时为 `unknown` 或其型号的首个单词。
  - `is_aipc`: `true` 表示当前环境为 Intel AIPC 平台, `false` 表示不是。
  - 该工具不接受任何参数, 传入参数会以退出码 `2` 报用法错误。
- `scripts\install-env.ps1`: 安装本技能需要的运行环境和依赖, 用法如下:
  ```powershell
  scripts\install-env.ps1
  ```
  - 默认输出 JSON Lines。`stage` 依次为 `uv`、`venv`、`requirements`、`wheels`, 耗时阶段有心跳行, 当前步骤内的 `progress` 为估算值。
  - 默认以后台模式运行(无需参数): 把状态和原始进度数据写入 `%USERPROFILE%\.openvino\tasks\@@NAME@@\install-env.json`, 供 `status.ps1` 读取, 任务结束即退出。只能以宿主后台任务方式运行, 用 `status.ps1` 获取进度和结果。
  - 可能的 `error.code`: `ENV_INSTALL_FAILED`。
- `scripts\download-model.ps1`: @@DOWNLOAD_TOOL_DESC@@, 用法如下:
  ```powershell
  scripts\download-model.ps1
  ```
  - 需先运行 `install-env.ps1`。@@DOWNLOAD_TOOL_STAGES@@
  - 成功的 `result`: `{"model_id", "model_dir", "already_present"@@CONVERT_RESULT_KEY@@}`; 模型已就绪时直接成功, `already_present` 为 `true`。
  - 后台模式同 `install-env.ps1`, 状态文件为 `download-model.json`, 下载阶段的原始进度数据为已下载/总字节数、速度和剩余时间。
  - 可能的 `error.code`: `VENV_MISSING`、`DOWNLOAD_FAILED`、`CANCELLED`。
- `scripts\status.ps1`: 对以后台模式运行的 `install-env` / `download-model` / `run` 进行状态查询(获取它们进度和结果的唯一方式), 用法如下:
  ```powershell
  scripts\status.ps1 -Tool <install-env|download-model|run> [-Wait 8]
  ```
  - 首次查询立即返回; 之后的查询阻塞 `-Wait` 秒(默认 8, 一般无需指定)后返回, 遇到终态或任务进程退出时立即返回。只输出**一行** JSON: 该工具的最新状态, 外加 `progress_line`(一行文字进度)和 `ui`。退出码: `0` 进行中或成功, `1` 出错, `2` 参数错误。
  - 可能的 `error.code`: 被查询工具的错误码, 以及 `TASK_NOT_FOUND`、`TASK_DIED`、`INVALID_ARGS`。
- `scripts\run.ps1`: @@RUN_STEP_DESC@@, 用法如下:
  ```powershell
  @@RUN_USAGE@@
  ```
  - 参数说明:
@@RUN_PARAMS_DOC@@
  - 需先运行 `install-env.ps1` 和 `download-model.ps1`, 本工具不会自动安装或下载。`stage` 依次为 `check-model`、`load-model`、`infer`、`save`。
  - 默认以后台模式运行(无需额外参数): 把状态和原始进度数据写入 `%USERPROFILE%\.openvino\tasks\@@NAME@@\run.json`, 用 `status.ps1 -Tool run` 获取进度和结果; 参数错误也通过状态查询返回。
  - 成功的 `result`: @@RUN_RESULT_FIELDS@@。
  - 可能的 `error.code`: `INVALID_ARGS`、`VENV_MISSING`、`MODEL_MISSING`、`GENERATION_FAILED`、`CANCELLED`。
