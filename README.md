# local-ov-skill-creator

把一个 [OpenVINO notebook]() 做成可直接发布的 Intel 本地 skill。

创建器本身是一个 skill: agent 读懂 notebook、向你确认产品决定、其余由脚本完成。



## 产出

`<name>\` 目录加 `<name>-<version>.zip`, 内含 `SKILL.md`、`bin\platform.ps1`(AIPC 检查)、免责声明, 以及 `install-env`、`download-model`、`run`、`status` 四个工具。模型下载和转换都在 `download-model` 里完成, `run` 可以离线。

v1 范围: 单进程、Python venv、一次请求出一个结果的 notebook。不支持持续会话、纯原生程序、常驻服务。

## 安装SKILL

### 手动方式
1. 下载 https://github.com/makejiang/skill-local-ov-skill-creator/archive/refs/heads/main.zip
2. 打开智能体的技能页面, 使用"上传技能"功能把 main.zip 安装到当前智能体中。


### 智能体自动方式
对智能体说:

>安装 skill: https://github.com/makejiang/skill-local-ov-skill-creator

**AI Agent 应该做的事情**:
1. 下载 https://github.com/makejiang/skill-local-ov-skill-creator/archive/refs/heads/main.zip
2. 把 main.zip 安装/注册到当前智能体(agent)的技能(skill)中。

## 使用示例

对智能体说:

> 把这个 OpenVINO notebook 做成一个 skill: https://github.com/openvinotoolkit/openvino_notebooks/tree/latest/notebooks/openvoice

智能体会依次做这些事:

1. 下载并逐 cell 读懂 notebook (不运行其中的代码), 找出模型、依赖、第三方源码、运行时联网的地方和许可证。
2. 问你产品决定并给出推荐默认值: 名字、参数、输出、支持的设备、非 AIPC 机器怎么办。
3. 写 `skill-spec.json`, 然后生成骨架:
   ```powershell
   scripts\new-skill.ps1 -Spec skill-spec.json -OutDir out
   ```

4. 参照 `src\examples\local-openvoice\` 写 `scripts\engine.py` 和 `scripts\convert_model.py`。
5. 校验并打包:
   ```powershell
   scripts\validate-skill.ps1 -SkillDir out\local-openvoice
   scripts\package-skill.ps1  -SkillDir out\local-openvoice
   ```
6. 报告产物目录、zip 路径和 `validate` 的 warnings。

产物 `local-openvoice-1.0.0.zip` 装进智能体之后, 就可以这样用:
> 用 reference.mp3 的音色把下面这句话读出来: 欢迎来到英特尔 AI PC 的世界。

首次使用时会先让你接受免责声明, 再依次安装环境、下载并转换模型, 最后生成 WAV 文件。

## 目录

| 路径 | 内容 |
| --- | --- |
| `src\SKILL.md` | 创建器的描述, 和具体操作步骤 |
| `src\docs\skill-spec.md` | `skill-spec.json` 的字段说明 |
| `src\examples\local-openvoice\` | 完整示例: spec、`engine.py`、`convert_model.py` |
| `src\scripts\` | `new-skill`、`vendor-source`、`validate-skill`、`package-skill` |
| `src\templates\` | 产物的 SKILL.md、`client.py`、`engine.py` 等模板 |
