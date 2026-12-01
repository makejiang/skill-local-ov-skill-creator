# skill-spec.json 参考

`scripts\new-skill.ps1` 的唯一输入。agent 读完来源笔记本、问完用户之后写出这个文件(UTF-8, 无 BOM)。完整的真实样例是 `examples\local-openvoice\skill-spec.json`, 写之前先对照它。

生成的包里会带一份补全后的副本 `scripts\skill_spec.json`, `client.py` 和 `download_model_cli.py` 在运行时读它。

## 字段

### 名字与文案

| 字段 | 必填 | 说明 |
| --- | --- | --- |
| `name` | 是 | 目录名, 形如 `local-<功能>`(小写字母、数字、连字符) |
| `version` | 是 | `x.y.z`, 新产物从 `1.0.0` 起 |
| `display_name` / `display_name_en` | 是 | 中文显示名 / 英文名 |
| `task_name_zh` | 是 | 一个中文短语, 填进「改用云端模型完成本次××任务」 |
| `log_prefix` | 是 | 日志文件名前缀, 小写 ASCII, 如 `openvoice` |
| `display_description` | 是 | 商店里的一句话中文简介, 末尾带「(仅限英特尔AIPC平台)」 |
| `detail_describe` / `use_cases` | 否 | 商店详情和示例提示词, 只写代码真正做到的事 |
| `store_type` | 否 | `meta.json` 的 `type`(商店分区), 默认 `英特尔用户专区`, 与所有已发布的 skill 一致 |
| `description_zh` | 是 | SKILL.md 的 `description:` 正文。必须有中英双语触发词, 并写明本地运行和输出位置 |
| `run_purpose_en` / `run_purpose_zh` | 是 | `run` 做什么: 英文进脚本注释, 中文进 SKILL.md 步骤 |
| `source.notebook_url` | 建议 | 来源笔记本地址, 写进「来源与差异」一节 |

### 运行环境

| 字段 | 必填 | 说明 |
| --- | --- | --- |
| `venv_name` | 是 | **每个产物专属**, 不要复用 `t2i-i2i-tts` 等共享 venv |
| `python_version` | 是 | 如 `3.12` |
| `venv_size_hint` | 否 | 写进安装步骤的提示, 如 `PyTorch、OpenVINO 等, 约 1 GB` |
| `requirements` | 是 | 依赖列表, **用 `==` 精确钉版本**(改版本才会触发已装用户重装)。`modelscope` 会被自动加上 |

### 模型

`models[]`(至少一项), 每项: `model_id`(ModelScope 上的 id)、`display_name`(免责声明里显示)、`dir_name`、`required_files`(**全部**要用到的文件, 校验用)、可选 `allow_patterns`(只下子集)和 `link`(不在 ModelScope 的出处)。

`models[]` 还可以写完整性钉: `revision`(ModelScope 的提交, 不写则跟随分支顶端)和 `sha256`(`{文件: 哈希}`, 列出的文件下载后逐个校验, 不符就不会落盘)。能查到就写上。

`fallbacks[]`(可选): ModelScope 上缺文件时的纯 HTTPS 备用来源, 每项 `dir_name`(必须对应一个 `models[].dir_name`)、`base_url`(https, 文件按 `<base_url>/<file>` 拼)、`files`(必须覆盖该模型的全部 `required_files`)、可选 `sha256`(`{文件: 哈希}`)。备用来源的每个文件在大小(与 `Content-Length` 相符)和哈希(有钉时)都通过后才会被接受, 重定向到非 https 地址会被拒绝。

`convert`(可选): 笔记本里有把模型转成 OpenVINO IR 之类的转换时设置。

| 字段 | 说明 |
| --- | --- |
| `enabled` | `true` 才会放出 `convert_model.py` |
| `dir_name` | 转换结果目录, 在 `%USERPROFILE%\.openvino\models\` 下, 不能和 `models[].dir_name` 重名 |
| `required_files` | 转换完成的判据, 都存在才把暂存目录改名 |
| `estimated_seconds` | 转换大约耗时, 用来调估算进度的快慢 |

`progress.download_share`(有转换时, 默认 60)是下载占进度条的百分比, 其余给转换。`progress.infer_step_name` 是 `run` 进度条上的阶段名(英文)。

### 第三方源码

`vendor[]`: 笔记本里 `git clone` 的仓库(见 ADR 0003), 每项:

| 字段 | 说明 |
| --- | --- |
| `name`、`license` | 显示名和许可证(进免责声明) |
| `repo` | `https://github.com/<owner>/<repo>` |
| `commit` | **完整 40 位 SHA**, 不接受分支名或标签 |
| `dest` | 装到 `scripts\vendor\<dest>\` |
| `include` | 只要仓库里的这些相对路径, 省略则整个仓库 |
| `patches[]` | `{file, replace: [[原文, 新文], ...]}`; 原文找不到就整体失败, 不会静默漏打补丁 |

仓库里找不到许可证文件时拒绝 vendoring。补丁每一处都要写进 `deviations`。

### 参数与输出

`params[]`, 每项:

| 字段 | 说明 |
| --- | --- |
| `name`、`flag` | `snake_case` 名和 `--kebab-flag`; 全部走 GNU 风格 `--flag value`, 没有位置参数 |
| `kind` | `string`(默认)、`text`(长文本, 用法里加引号)、`int`、`float`、`flag`(开关)、`input_file`(必须存在且非空, 相对路径相对调用目录)、`device`(推理设备, 见下) |
| `help` | 中文说明, 进 SKILL.md 的参数表 |
| `required`、`default`、`choices`、`choice_help`、`min`、`max`、`exts`、`placeholder` | 可选 |

`exactly_one_of`: 如 `[["text", "source_audio"]]`, 每组必须且只能给一个。

推理设备用 `kind: "device"`(名为 `device` 的参数必须用它, 且最多一个): `choices` 列设备类别, 取 `cpu`、`gpu`、`npu` 中的若干个, `default` 必须在其中。用户可以传 `cpu`、`gpu`、`gpu.0`、`gpu.1` …(不区分大小写); 有多块 GPU 时 `gpu` 即 `gpu.0`。`engine.py` 用 `ov_device.openvino_device(core, ctx["device"])` 换成 OpenVINO 设备名, 本机没有该设备时报 `INVALID_ARGS` 并列出可用设备。

`output`:

- `kind: "file"`: 需要 `ext`(如 `.wav`、`.png`)、`dir`(`%USERPROFILE%` 下的文件夹, 如 `Music`、`Pictures`)、`prefix`、`result_key`。创建器会自动加 `--output` 参数, 并保证拒绝 UNC 路径、符号链接和扩展名不符。
- `kind: "text"`: 结果是要直接呈现给用户的内容, 需要 `result_key`, 并且必须写 `result_presentation`(中文, 进「结果呈现」一节), `engine.run` 返回的 dict 里要有这个键。

`result_fields[]`: `{key, desc}`, 只用于 SKILL.md 的结果字段说明; `engine.run` 要真的返回它们。

`status.run_success_label`(英文)和 `status.run_result_hint`(英文, 不能以 `Then` 开头)进 `info.json`, 被共享的 `status.ps1` 拼进进度提示。

### 平台门控

- 语言参数: 名为 `language`、`lang` 或以 `_language`、`_lang` 结尾(如 `target_language`、`src_lang`)且 `choices` 含中文(`zh`、`zh-CN`、`chinese`)的参数, `default` 必须是该中文值, 否则 spec 校验失败。
- `non_aipc`: `cloud`(默认, 非 AIPC 的 Intel Windows 机器征得同意后改用云端)、`cpu`(仅用 CPU 在本地跑, 需要有 `kind: "device"` 且 `choices` 含 `cpu` 的参数)、`unsupported`。
- 只生成通用主包, 不生成 `workbuddy`、`qwenwork` 等宿主变体; spec 里不要写 `hosts`(写了会被拒绝)。
- 水印: 创建器不加水印。产物输出图片、视频时, 是否需要加水印由使用者自行处理。
- 许可证: `vendor[].license` 是 GPL、LGPL、AGPL 等 copyleft 许可证时拒绝 vendoring。
- 输出位置: `new-skill.ps1` 和 `package-skill.ps1` 拒绝写进任何 `src\skills\` 目录树。

### 偏离清单

`deviations[]`: 每一条中文, 写清为满足离线运行、仓库契约而偏离笔记本的地方(换掉的依赖、打过的补丁、没有带进来的交互部分)。vendoring 的来源和提交会自动列进去。
