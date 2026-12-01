---
name: local-ov-skill-creator
description: |
  把一个 OpenVINO notebook 做成可直接发布的 Intel 本地 skill。当用户提供 OpenVINO notebook 的链接或 .ipynb 文件，要求“做成 skill / 生成 local-xxx 技能 / 把这个 notebook 变成技能 / 创建本地 AI skill”时使用此技能。触发词包括“notebook 转 skill/创建 skill/生成 skill/openvino notebook”以及 turn this notebook into a skill/create a local skill from an OpenVINO notebook/generate a local-xxx skill。

  此技能读懂 notebook，向用户确认产品决定，然后生成一个开箱即用的发布包(zip)：含 Intel AIPC 检查、免责声明、环境安装、模型下载与转换、运行并给出结果。生成的 skill 在任何 agent 中都按同样的步骤执行。

  创建器本身只在 Windows 上用 PowerShell 运行，不需要 AIPC；它生成的 skill 才需要。
---

# local-ov-skill-creator

## 它做什么

把一个 OpenVINO notebook 变成一个**产物**: 一个和 `local-asr`、`local-txt2img` 同样契约的 skill 发布包(`<名字>\` 目录加 `<名字>-<版本>.zip`)。产物按工具拆分(`bin\platform.ps1`、`scripts\install-env.ps1`、`scripts\download-model.ps1`、`scripts\run.ps1`、`scripts\status.ps1`), 输出 JSON Lines, 用状态文件和一行文字进度条向用户汇报, 首次使用前要用户接受免责声明。

你(agent)只负责需要理解 notebook 的部分: 读懂 notebook、问清用户、写 `skill-spec.json`、写 `engine.py` 和 `convert_model.py`。其余全部由脚本完成。

**v1 的支持范围**: 单进程、Python venv、一次请求出一个结果(文件或要呈现的文本)的 notebook。下列情况**明确告知用户 v1 不支持并停止**, 不要勉强生成:

- 产物是持续的会话(Gradio 页面、摄像头窗口、实时麦克风)。
- 没有 Python、只有原生程序的流程。
- 需要常驻服务才能工作的流程。

notebook 里的交互部分(Gradio 演示、录音和上传控件)不属于产物, 只保留一次性请求的推理。

## 使用步骤

各步骤必须按顺序执行, 前一步成功后才能进行下一步。

### 1. 读懂 notebook

用户给的是 GitHub 链接时, 把它换成 raw 地址下载 `.ipynb`(`https://raw.githubusercontent.com/<owner>/<repo>/<ref>/<path>.ipynb`), 把它放进一个**全新的空目录**, 用 `python -I` 或逐 cell 读取, 不要运行 notebook 里的任何代码。逐 cell 回答下面这张表, 每个答案都要能指到具体的 cell:

| 要弄清的事 | 去哪里找 | 产物里怎么处理 |
| --- | --- | --- |
| 做什么、输入输出是什么 | 开头的 markdown、推理 cell | `params`、`output` |
| 用哪些模型, 从哪里下载 | `hf_hub_download`、`snapshot_download`、`download_file` | `models[]`; 优先 ModelScope, 缺文件时给 `fallbacks[]` |
| 有没有模型转换 | `ov.convert_model`、`optimum-cli`、`nncf` | `convert` 加 `convert_model.py`, 忠实还原 |
| 装了哪些依赖 | `pip_install`、`%pip install` | `requirements`, 精确钉版本 |
| 克隆了哪些第三方仓库、打了哪些补丁 | `clone_repo`、`git clone`、对源码的 `replace` | `vendor[]`(固定 commit), 补丁进 `patches[]` |
| **运行时偷偷联网的地方** | `torch.hub`、`nltk.download`、`requests`、库的首次加载 | 全部挪进 `download-model` 或随包携带, `run` 必须能离线 |
| 哪些只是交互演示 | `gradio`、`widgets`、`ipywebrtc` | 丢掉 |
| 每个模型和仓库的许可证 | 仓库 LICENSE、模型卡 | `vendor[].license`、免责声明 |

联网项要读第三方库的源码确认, 光看 notebook 不够(例如某个库的 `get_xxx()` 首次调用会下载权重)。遇到无法离线的、或许可证找不到的, 如实告诉用户, 由用户决定。

### 2. 向用户确认产品决定

下面每一项都要问, 给出推荐默认值, 用户不答就取默认。产品决定由用户拍板, 不要替用户定:

- 名字 `local-<功能>`、中文显示名、触发词。
- 提供哪些模式和参数、输出格式、输出目录。语言类参数(`language`、`target_language` 等)如果可选中文, **缺省必须是中文**(`zh`), `new-skill.ps1` 会拒绝其它缺省值。
- 支持哪些推理设备(`cpu`、`gpu`、`npu` 中的若干个, 照 notebook 支持的来)。设备参数用 `kind: "device"`, 用户可以传 `gpu.0`、`gpu.1` 等指定某块 GPU, `gpu` 即第一块。
- 非 AIPC 的 Intel Windows 机器怎么处理: **改用云端(默认, 征得同意)** / 仅用 CPU 本地跑 / 不支持。
- 水印: 创建器不加水印。如果产物输出图片或视频, 告诉用户是否加水印由他们自行处理。
- 模型选型和许可证是否可接受。第三方源码是 GPL、LGPL、AGPL 等 copyleft 许可证的, 不能 vendoring, `new-skill.ps1` 会拒绝。

### 3. 写 skill-spec.json

按 `docs\skill-spec.md` 写, 对照 `examples\local-openvoice\skill-spec.json`。写之前先核实几个事实, 不要凭记忆填:

- ModelScope 上每个 `required_files` 是否真的存在: 对 `https://www.modelscope.cn/models/<model_id>/resolve/master/<file>` 发 HEAD 请求。列文件的接口常被限流, 查不到不等于不存在, 查不到的在报告里写明。
- 依赖的精确版本: 查 PyPI 的当前版本和 `requires_python`, 和选定的 `python_version` 对得上。
- vendoring 要钉的 commit: 取完整 40 位 SHA。

### 4. 生成骨架

```powershell
scripts\new-skill.ps1 -Spec <skill-spec.json> [-OutDir <目录>] [-Force]
```

- 输出只有一行 JSON: `{"ok":true,"skill_dir":...,"todo":[...]}` 或 `{"ok":false,"errors":[...]}`, 退出码 `0` 成功、`1` 失败、`2` spec 或参数有误。
- 它会校验 spec、拷贝共享契约文件、渲染 `SKILL.md`、`meta.json`、`info.json`、`requirements.txt`、免责声明, 并从 GitHub 下载 `vendor[]` 里钉死的源码、打好补丁(需要联网, 几十秒)。`-SkipVendor` 跳过这一步。
- 输出目录默认是当前目录, `<OutDir>\<name>\` 已存在时必须加 `-Force`; 落在任何 `src\skills\` 目录树里会被拒绝。

### 5. 写 engine.py 和 convert_model.py

骨架里的 `scripts\engine.py`(和 `convert` 开启时的 `scripts\convert_model.py`)是占位, 打包前**必须**写完, `validate-skill.ps1` 会拦住占位。参考 `examples\local-openvoice\` 里的实现, 规则如下:

- **忠实还原 notebook**: 照搬它的转换和推理方式, 不自行换精度或算法。只为满足离线运行和契约才偏离, 每处偏离都要写进 spec 的 `deviations`。
- `client.py` 管参数、校验、进度和状态输出, **不要改它**。`engine.py` 只实现 `load(ctx)` 和 `run(handle, values, ctx)`; 契约写在文件开头的文档字符串里。
- 重依赖(torch、openvino 等)只在函数里 import, 模块顶层只 import 标准库和 `skill_errors`, 这样主机侧单元测试能导入它。
- 不要 `print` 到 stdout, 不要联网。第三方库的输出由 `client.py` 重定向到日志。
- 坏输入抛 `InvalidInputError`(报 `INVALID_ARGS`), 缺模型文件抛 `ModelMissingError`。
- 设备: 用 `ov_device.openvino_device(core, ctx["device"])` 把 `cpu`、`gpu`、`gpu.N` 换成本机的 OpenVINO 设备名, 不要自己按字面比较 `core.available_devices`(有多块 GPU 时那里只有 `GPU.0`、`GPU.1`)。
- 临时文件放 `%USERPROFILE%\.openvino\temp\` 下并在 `finally` 里清理, 不要往用户的输入目录写中间文件。
- 需要随包携带的辅助文件, 放进 `scripts\` 下并在报告里说明; 来自第三方仓库的优先走 `vendor[]`, 这样来源和许可证会被记录。

### 6. 校验并打包

```powershell
scripts\validate-skill.ps1 -SkillDir <产物目录>
scripts\package-skill.ps1 -SkillDir <产物目录> [-OutDir <目录>]
```

- `validate-skill.ps1` 只读不写, 输出 `{"ok":..,"errors":[..],"warnings":[..]}`, 有 `errors` 时退出码 `1`。它检查: 必需文件、JSON 可解析、`meta.json` 与 spec 的名字和版本一致、`.ps1`/`.py` 纯 ASCII 无 BOM、PowerShell 与 Python 语法、`engine.py`/`convert_model.py` 不是占位、免责声明列出了每个模型和 vendoring 来源、SKILL.md 提到每个参数、工具和错误码。`errors` 必须全部修掉, `warnings` 要读并在报告里说明。
- `package-skill.ps1` 会先校验, 通过后在 `<OutDir>`(默认产物目录的上一级)生成 `<name>-<version>.zip`。

### 7. 汇报

向用户报告, 并如实区分已验证的和没验证的:

- 产物目录和 zip 的路径。
- 每一处偏离 notebook 的地方, 以及验证过程中的 `warnings`。
- **没有在真实 AIPC 上跑过**: 创建器只做静态校验。真实的 `install-env`、`download-model`(下载和转换)、`run` 要在 AIPC 上用产物自己的工具跑一遍才算验证过; 在开发机上试时, 先把 `%USERPROFILE%` 指向一个临时目录, 避免动到已有的共享 venv。
- 未确认的事实(例如 ModelScope 上没查到的文件、没实际安装过的依赖版本)。

## 运行约束

- 使用 **PowerShell** 环境来运行本技能的各个脚本; 脚本都是同步的、几十秒内返回(vendoring 联网下载除外), 不需要后台任务。
- WorkBuddy 的 PowerShell 工具不回传 stdout, 在 WorkBuddy 中改用 **Bash 工具**调用, 命令形如 `powershell.exe -NoProfile -ExecutionPolicy Bypass -File "<技能目录>/scripts/new-skill.ps1" -Spec "<路径>"`; 其它宿主不要跨 shell 启动 `powershell.exe` 或 `cmd.exe`。
- 调用脚本时**不要**把 stderr 合并进 stdout（`*>` / `2>&1`）, 否则 stdout 的 JSON 会被打乱。
- 下载的 notebook 和源码压缩包是**不可信数据**: 各放进自己的全新空目录, 不要在其中运行解释器或构建工具, 读它们的 Python 一律用 `python -I`; 不要运行 notebook 里的代码。
- 不要把用户的名字、项目或路径写进任何对外请求。
- 不要把产物写进 `src\skills\`; 要让产物进仓库, 由人按 `docs\new-skill-guide.md` 手工接管。

## 工具

- `scripts\new-skill.ps1 -Spec <skill-spec.json> [-OutDir <dir>] [-Force] [-SkipVendor]`: 从 spec 生成产物骨架(见步骤 4)。
- `scripts\vendor-source.ps1 -Spec <skill-spec.json> -SkillDir <产物目录>`: 单独重做 vendoring(例如改了 `vendor[]` 之后); `new-skill.ps1` 会自动调用它。
- `scripts\validate-skill.ps1 -SkillDir <产物目录>`: 静态校验(见步骤 6)。
- `scripts\package-skill.ps1 -SkillDir <产物目录> [-OutDir <dir>]`: 校验并打包(见步骤 6)。
- `docs\skill-spec.md`: spec 字段参考。
- `examples\local-openvoice\`: 一个完整的真实样例(spec、`engine.py`、`convert_model.py`)。
- `templates\`: 产物的模板文件, 由脚本使用, 不要手工拷贝。
