# 参数全表

`scripts/moss-gen.ps1` 的全部参数。插件工具（`moss_gen` / `moss_edit`）是它的薄壳，参数一一对应，只是名字换成 camelCase（`-LoraChain` → `loraChain`）。

## 动作

| `-Action` | 作用 |
|---|---|
| `status` | 服务状态、显存、权重清单 |
| `models` | 只列权重文件与体积 |
| `start` | 启动 ComfyUI（已在跑则直接返回） |
| `stop` | 停掉 ComfyUI 进程树 |
| `gen` | 文生图 / 图生图 / 控制模式 |
| `edit` | 参考图编辑 |
| `probe` | 对 `/object_info` 核对依赖节点是否存在 |

## 提示词与文字

| 参数 | 默认 | 说明 |
|---|---|---|
| `-Prompt` | `''` | 自然语言长句。要渲染的文字用引号框住，引号后别紧跟标点 |
| `-Negative` | `nsfw, worst quality, bad anatomy, watermark, jpeg artifact` | 负向词 |
| `-Layout` | `''` | JSON 字符串 / `@路径` / `.json` 路径。把多块文字用 bbox 钉死，见 [layout](layout.md) |
| `-Summary` | `moss` | 文件名前缀，`MOSS-Picture\<summary>_<NNN>.png` |
| `-OutDir` | 脚本上级目录下的 `MOSS-Picture` | 输出目录 |

## 画布与采样

| 参数 | 默认 | 说明 |
|---|---|---|
| `-Width` / `-Height` | `1024` | 生成尺寸；img2img 时会把底图缩放到这个尺寸 |
| `-Steps` | `25` | 步数 |
| `-Cfg` | `2.5` | CFG |
| `-Seed` | `-1` | 负数 = 随机；固定 seed 可复现 |
| `-Sampler` | `er_sde` | `euler` / `er_sde` 等 |
| `-Scheduler` | `simple` | `normal` / `simple` 等 |
| `-Shift` | `0.0` | 保持 0。非 0 插入 `ModelSamplingSD3`，会出整幅彩色雪花 |
| `-SlgSingleLayer` | `22` | `SkipLayerGuidanceDiTSimple` 跳过的单层号；`-1` 关闭 |
| `-TimeoutSec` | `1800` | 单次生成预算 |

## 权重

| 参数 | 默认 | 说明 |
|---|---|---|
| `-Unet` | `moss_image_sft_nvfp4.safetensors` | DiT 主干；bf16 档换 `moss_image_sft_bf16.safetensors` |
| `-ClipName` | `qwen3.5_9b_w4a8_gptq.safetensors` | 文本编码器 |
| `-VaeName` | `flux2-vae_small.safetensors` | VAE |
| `-LoraName` | `''` | 单槽 LoRA（空 = 不挂） |
| `-LoraStrength` | `1.0` | 该 LoRA 强度 |
| `-LoraChain` | `@()` | 多 LoRA：`文件名:强度`，按顺序串联，优先于 `-LoraName` |
| `-NoLora` | 关 | 不挂任何 LoRA |

`-LoraChain` 只在普通 t2i 生效。depth / colour / tile 三种控制模式下 LoRA 槽让给控制适配器。

## 图生图

| 参数 | 默认 | 说明 |
|---|---|---|
| `-InitImage` | `''` | 底图。会被复制进 ComfyUI 的 `input\` |
| `-Denoise` | `0.6` | 重绘强度。0.40–0.45 只改细节；0.50 保构图改字；0.55–0.65 能长出新元素 |

## 结构控制

| 参数 | 默认 | 说明 |
|---|---|---|
| `-DepthMap` | `''` | 深度图（灰度，白=近） |
| `-ColorMap` | `''` | 色块图 |
| `-CtrlStrength` | `1.0` | 控制强度 |
| `-CtrlEnd` | `1.0` | 控制生效到第几步（0–1） |
| `-Tile` | `''` | tile 引导图（放大精修） |
| `-TileAdapter` | `moss-tile-control\beta3\epoch2\adapter_model.safetensors` | tile 适配器（相对 `models\loras`） |
| `-TileStrength` | `1.0` | tile 强度 |
| `-TileEnd` | `1.0` | tile 生效到第几步（0–1） |

控制模式会加载 `moss_image_color_depth_control.safetensors`，并把 8 步档自动抬到 25 步 / CFG 2.5。

## 参考图编辑（`-Action edit`）

| 参数 | 默认 | 说明 |
|---|---|---|
| `-InitImage` | 必填 | 要修改的图 |
| `-Prompt` | 必填 | 修改指令，例如「把领带改成深红色，其余一切保持不变。」 |
| `-EditLora` | `moss_image_edit_lora_rank_64_bf16.safetensors` | edit LoRA（相对 `models\loras`） |
| `-EditFormat` | `Moss-Image-Edit` | `Moss-Image-Edit` / `ai-toolkit` / `ai-toolkit (kv_cache off)` |
| `-EditStrength` | `1.0` | edit LoRA 强度 |
| `-EditImageStrength` | `1.0` | 参考图影响力 |
| `-ExtraRef` | `@()` | 额外参考图（同一角色的其它角度），最多再 9 张 |

edit 走的是文本编码器里的视觉输入，不是 img2img：它从噪声起步，`-Denoise` 对它无效。

## Spectrum 加速

| 参数 | 默认 | 说明 |
|---|---|---|
| `-NoSpectrum` | 关 | 关掉隐状态预测（A/B 对照用） |
| `-SpectrumWarmup` | `8` | 前 N 步照实跑 |
| `-SpectrumGuard` | `8` | detail guard 步数 |
| `-SpectrumDebug` | 关 | 打调试输出 |

步数 <20 或控制模式下自动跳过。

## QC 钩子

| 参数 | 默认 | 说明 |
|---|---|---|
| `-Qc` | 关 | 保存后调用 `DESK_CLI` 指定的审图 CLI |
| `-QcSamples` | `3` | 采样次数 |
| `-QcMinHits` | `2` | 多数票门槛 |
| `-QcFocus` | `''` | 额外关注点，透传 `--focus` |
| `-QcAll` | 关 | 放宽标签集（`--hard false`） |
| `-QcReview` | 关 | 判废时调 `review.ps1` |

调用约定：

```
<DESK_CLI> qc --image <file> --samples N --min-hits N --hard true|false [--focus <text>]
```

标准输出里 `@@DESK@@ <base64 json>` 行被解析成 `{"verdict":"pass|fail","confirmed":[{"tag":"...","part":"..."}]}`。没有 `DESK_CLI` 时静默跳过。

## 其它

| 参数 | 说明 |
|---|---|
| `-Force` | 有别的服务占着 `SD_PORT` 也强行启动 |
| `-NoStart` | 不自动拉起 ComfyUI，服务没在跑就直接报错 |

## moss-inpaint.ps1

| 参数 | 默认 | 说明 |
|---|---|---|
| `-InitImage` | 必填 | 源图 |
| `-Mask` | 必填 | 黑白 PNG，白 = 重绘区 |
| `-Prompt` | 必填 | 掩码区内要长成什么样 |
| `-Negative` | `worst quality, bad anatomy, ...` | 负向词 |
| `-Summary` | `掩码重绘` | 文件名前缀 |
| `-Width` / `-Height` | `0` | 0 = 跟随原图（按 16 取整） |
| `-Steps` / `-Cfg` | `25` / `2.5` | |
| `-Denoise` | `1.0` | 掩码内全量重生，一般不要改 |
| `-Seed` | `-1` | |
| `-SlgSingleLayer` | `22` | `-1` 关闭 |
| `-LoraName` / `-LoraStrength` | `''` / `1.0` | 可选单 LoRA |
| `-OutDir` | `MOSS-Picture` | |
| `-Server` | `http://127.0.0.1:8188` | |
| `-TimeoutSec` | `1200` | |
| `-NoStart` | | 不自动起服务 |

`-Mask` 的尺寸会跟随 `-InitImage`；掩码边缘要贴着目标画，切进无关区域会长出新内容。
