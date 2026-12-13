# dsh-moss-suite

把本地 ComfyUI 上的 **MOSS-Image** 生图能力，包成一组 DSH 插件工具：
`moss_status` / `moss_models` / `moss_gen` / `moss_edit` / `moss_stop`。

工作流图只有一份真相源——`scripts/moss-gen.ps1`；插件本身只做参数校验、后台任务进度条和产物路径收集，不重新实现一遍 ComfyUI 节点图（两套实现第一次改参数就会漂移）。

- 提示词是**自然语言长句**，不是 SD 的 tag 串。
- 中文 / 英文文字可以直接画进画面（招牌、门头、海报、价目表、包装）。
- 参考图编辑：给一张图和一句修改指令，画面其余部分逐像素保留。
- 布局控制：把多块文字用 bbox 钉在指定位置。
- 结构控制：depth map / colour map / tile 三个控制入口。

---

## 1. 它需要什么

### 1.1 后端

| 项 | 要求 |
|---|---|
| ComfyUI | 0.42 或更高（需要 `EmptyFlux2LatentImage`、`TextEncodeMOSSImageEdit`、`MOSSImageControl`、`MossTileControl*`、`SpectrumMOSSImageAdaptive` 这些节点） |
| Python / torch | **torch 2.9.1+cu130**。cu128 下 MOSS 的融合算子（`rms_adaln` / `rms_rope_split_half`）只打 WARNING 并回退到 eager，效果不可靠 |
| 显存 | 12 GB 可跑 NVFP4 量化档；bf16 档建议 16 GB+ |
| 端口 | 默认 `127.0.0.1:8188` |

### 1.2 权重

本仓库**不附带任何权重**。按下面这几个文件名放进 ComfyUI 对应的目录，脚本默认值就是照它们写的：

| 目录 | 文件 | 说明 |
|---|---|---|
| `models/diffusion_models` | `moss_image_sft_nvfp4.safetensors` | DiT 主干（NVFP4，约 4.3 GB）。用 bf16 档就传 `-Unet moss_image_sft_bf16.safetensors` |
| `models/text_encoders` | `qwen3.5_9b_w4a8_gptq.safetensors` | 文本编码器（W4A8 量化，省显存的关键） |
| `models/vae` | `flux2-vae_small.safetensors` | VAE |
| `models/loras` | `MOSS-8steps-dmd.safetensors` | 8 步 DMD 蒸馏 LoRA（快档用） |
| `models/loras` | `moss_image_color_depth_control.safetensors` | depth / colour 控制适配器 |
| `models/loras` | `MOSS-CROWN-Image-Edit-Anime2Real...` 等 edit LoRA | 参考图编辑用，`-EditLora` 指定 |
| `models/loras` | `MossTileControl*` 适配器 | tile 控制用，`-TileAdapter` 指定 |

权重请从各自的官方发布渠道获取，遵守其随附许可——它们**不在**本仓库的 MIT 授权范围内（见 [NOTICE.md](NOTICE.md)）。

### 1.3 脚本

需要 `pwsh` 7 或 Windows PowerShell 5.1。脚本按 5.1 也能跑写（UTF-8 BOM + 显式 UTF-8 请求体）。

---

## 2. 安装

### 2.1 挂到 DSH

1. 把本仓库放到一个目录，例如 `<repo>`。
2. 让插件能找到脚本，二选一：
   - 在插件配置里设 `workspaceDir: "<repo>"`（脚本会自动找 `<repo>/scripts/moss-gen.ps1`）；
   - 或把 `scripts/moss-gen.ps1`、`scripts/moss-inpaint.ps1` 复制到会话工作区根目录。
3. 在 profile 的 `cordis.patch.yml` 里挂上本包（和 `cordis.patch.yml` 中给的那段一致）：

```yaml
- insert:
    - id: moss-suite
      name: dsh-moss-suite
```

4. 重启桌面版（宿主在挂载时 import 一次源码，改完必须重启）。

配置项（都写在 `id: moss-suite` 这一段下）：

| 键 | 默认 | 说明 |
|---|---|---|
| `workspaceDir` | 空（= 会话 cwd） | 找 `moss-gen.ps1` 的根目录 |
| `scriptPath` | 空 | 直接指定 `moss-gen.ps1` 绝对路径，优先级最高 |
| `outputDir` | `MOSS-Picture` | 出图目录（相对工作区） |
| `timeoutSec` | `1200` | 单次生成预算 |
| `enabled` | `true` | 总开关 |

### 2.2 不用插件，直接跑脚本

插件是薄壳，脚本自己就能用：

```powershell
.\scripts\moss-gen.ps1 -Action status
.\scripts\moss-gen.ps1 -Action start
.\scripts\moss-gen.ps1 -Action models
.\scripts\moss-gen.ps1 -Action gen -Prompt "街角面包店，木招牌上写着 FRESH BREAD，清晨侧光。" -Width 1024 -Height 1024 -Steps 25 -Cfg 2.5 -Summary bread-sign
.\scripts\moss-gen.ps1 -Action edit -InitImage ref\a.png -Prompt "把领带改成深红色，其余一切保持不变。" -Summary recolor
.\scripts\moss-gen.ps1 -Action stop
```

环境变量（都可以不设）：

| 变量 | 默认 | 说明 |
|---|---|---|
| `COMFY_ROOT` | 自动探测 | ComfyUI 安装目录（含 `main.py`）。探测顺序：`C:\ComfyUI`、`D:\ComfyUI`、`%ProgramFiles%\ComfyUI`、`$HOME\ComfyUI`；都不中就必填 |
| `COMFY_PY` | `<COMFY_ROOT>\venv\Scripts\python.exe` | 启动 ComfyUI 用的 python |
| `COMFY_PORT` | `8188` | 端口 |
| `SD_PORT` | `7860` | 另一条占显卡的服务端口，仅用于提示 |

脚本不硬编码任何安装路径。`moss-inpaint.ps1` 的输入图必须放在 `<COMFY_ROOT>\input\`（ComfyUI 的 LoadImage 只能读这个目录），所以它同样要求 `COMFY_ROOT`。

没设置 `COMFY_ROOT` 时：`-Action status` 仍会报端口与显存，`-Action models` 提示未设置，`-Action gen/edit` 直接报错退出——不会去猜你的 python 在哪，也不会误杀别的 Python 进程。

`-Action`：`status` / `models` / `start` / `stop` / `gen` / `edit` / `probe`。
`probe` 会对着 `/object_info` 逐个核对本脚本依赖的节点是否存在，装完先跑它。

---

## 3. 工具速查

| 工具 | 做什么 |
|---|---|
| `moss_status` | ComfyUI 是否在线、显存占用、权重清单。秒回，不会自动启动服务 |
| `moss_models` | 列出 `diffusion_models` / `text_encoders` / `vae` / `loras` 里的文件与体积 |
| `moss_gen` | 文生图。后台 job + 进度条；支持 layout、img2img、depth/colour/tile 控制 |
| `moss_edit` | 参考图编辑。给一张图和一句指令，其余部分保持 |
| `moss_stop` | 停掉 ComfyUI，把显存还回去 |

`moss_gen` 的 `summary`（3–15 字）是必填的，它决定文件名 `MOSS-Picture\<summary>_<NNN>.png`。

---

## 4. 采样三档

| 档 | steps | CFG | sampler / scheduler | LoRA | 用途 |
|---|---|---|---|---|---|
| 标准 | 25 | 2.5 | `er_sde` / `simple` | 不挂 | 官方模板值，日常 |
| 高质量 | 50 | 3.0 | `euler` / `normal` | 不挂 | 交付图 |
| 快档 | 8 | 1.0 | `er_sde` / `simple` | `MOSS-8steps-dmd` @1.0 | 扫构图、试种子 |
| 控制档 | 25 | 2.5 | `euler` / `normal` | 槽位让给控制适配器 | `-DepthMap` / `-ColorMap` / `-Tile` |

几个自动行为：

- `-DepthMap` / `-ColorMap` 会把 LoRA 槽让给 `moss_image_color_depth_control` 适配器，并自动把 8 步档抬到 25 步 / CFG 2.5。
- `-Tile` 同上，LoRA 槽让给 tile 适配器。
- 普通 t2i 且步数 ≥20 时，自动插入 `SpectrumMOSSImageAdaptive`（预测后半段 schedule，提速）。
- `-Shift` 保持 0。非 0 会插入 `ModelSamplingSD3`，MOSS 会出整幅彩色雪花。

---

## 5. 文字与布局

MOSS-Image 的文字渲染是它相对 SD 系的主要优势。规则很简单：**给多少字就写多少字——没给的字模型会自己编，而且编得非常像真的。**

- 单块文字直接写进 `-Prompt`，用引号框住，**引号后不要紧跟标点**（标点会被当成正文画上去）。
- 画面里文字块一多，就必须用 `-Layout` 逐块钉 bbox，否则模型会自由发挥补内容。

```jsonc
{
  "summary": { "caption": "整张图的总体描述" },
  "items": [
    { "label": "text", "caption": "顶部标题，黑体", "text": "城市夜跑",
      "bbox": [40, 80, 140, 920] },
    { "label": "object", "caption": "中间的跑者" },
    { "label": "text", "caption": "右下角小字", "text": "10.24  19:00",
      "bbox": [880, 640, 940, 960] }
  ]
}
```

`bbox` 是 `[y0, x0, y1, x1]`，单位自动识别：

- 全绝对值 ≤1 → 当成比例；
- ≤1000 → 当成千分比（ComfyUI 的框选约定）；
- 更大 → 当成以画布中心为原点的像素。

`label` 三选一：`object` / `character` / `text`（`text` 必须带 `text` 字段）。给 `-Layout layout.json` 或 `-Layout '<inline json>'`，不写 `bbox` 的 item 就是纯描述。

pinned-text 的完整例子见 `examples/layout-poster.json`。

---

## 6. 参考图编辑（`-Action edit`）

给一张图和一句指令，画面其余部分逐像素保留。适合换背景、换衣服、改局部颜色或道具、改表情、加文字、提画质。

```powershell
.\scripts\moss-gen.ps1 -Action edit -InitImage a.png -Prompt "把墙上的挂历换成 2026 年，其余保持不变。" -Summary calendar
```

- 做不了「整身换装 + 复杂新场景」那类整图重构——那种用 `-Action gen -InitImage a.png -Denoise 0.6~0.7`。
- `-ExtraRef` 可以再给最多 9 张同一角色的其它角度；参考图越多越压住指令，只适合锁角色，不适合换场景。
- `-EditFormat` 默认 `Moss-Image-Edit`，另有 `ai-toolkit` / `ai-toolkit (kv_cache off)`。

### img2img 的 denoise 三段

| denoise | 行为 |
|---|---|
| 0.40–0.45 | 只改细节，**加不出**新物体或新文字 |
| 0.50 | 保住构图与已有文字，可改字换风格 |
| 0.55–0.65 | 能长出招牌与文字，但位置由模型自选，人物质感会被重绘 |

### 掩码重绘

`scripts/moss-inpaint.ps1` 走 `SetLatentNoiseMask`：掩码外完全不去噪，掩码内 `denoise=1.0` 全量重生。适合「拿掉一块东西，别的地方一个像素都别动」。

```powershell
.\scripts\moss-inpaint.ps1 -InitImage photo.png -Mask mask.png -Prompt "a plain wooden door, even daylight." -Summary masked-repaint
```

掩码是黑白 PNG，白=重绘区。掩码边缘贴着要处理的物体画，别切进相邻区域，否则会长出新东西。

---

## 7. 可选的 QC 钩子

`moss_gen -Qc` 会在保存后调用你指定的外部审图 CLI，把 PASS/FAIL 打在生成日志里。本仓库**不带**判废引擎，只认这个调用约定：

```
<DESK_CLI> qc --image <file> --samples N --min-hits N --hard true|false [--focus "..."|...]
```

用环境变量 `DESK_CLI` 指向任意实现该约定的脚本；标准输出里带 `@@DESK@@ <base64 json>` 行时会被解析成 `{verdict, confirmed[]}`。顺手写一个自己的判废器也就几十行，接进来即可。

`-QcReview` 还会调用脚本同目录下的 `review.ps1 -Path <img> -Reason <text> -Next <text> -Summary <s> -Verdict reject`（可选，没有就跳过）。

---

## 8. 本地配方覆盖 `recipes.local.json`

不想改脚本就换自己的默认值：在仓库根目录放一个 `recipes.local.json`（已在 `.gitignore` 里）。

```json
{
  "Steps": 32,
  "Cfg": 2.8,
  "Sampler": "euler",
  "Scheduler": "normal",
  "Negative": "worst quality, bad anatomy, extra fingers, watermark, text",
  "LoraChain": ["my-style.safetensors:0.7", "my-detail.safetensors:-0.3"]
}
```

- 只在命令行**没传**该参数时生效（`$PSBoundParameters` 判断），显式参数永远优先。
- 支持的键：`Steps` / `Cfg` / `Sampler` / `Scheduler` / `LoraName` / `LoraStrength` / `LoraChain` / `Negative` / `Unet` / `ClipName` / `VaeName`。

`LoraChain` 格式是 `文件名:强度`，省略强度就用 `-LoraStrength`。只在普通 t2i 生效；控制模式下 LoRA 槽让给控制适配器。

---

## 9. 排障

| 症状 | 原因 / 修法 |
|---|---|
| `ComfyUI python not found` | 设 `COMFY_ROOT` 或 `COMFY_PY` |
| 提交后整幅彩色雪花 | 检查有没有传 `-Shift > 0`；不要插 `ModelSamplingSD3` |
| 中文提示词变成一堆 `?` | PowerShell 5.1 把字符串 body 按 ISO-8859-1 编码。脚本已用 `[System.Text.Encoding]::UTF8.GetBytes()` 显式发字节——自己新写提交代码时照抄这一行 |
| 8 步 DMD 配 25 步 tile / 控制 → 满幅半调网格 | DMD 是 8 步蒸馏；控制档由脚本自动不挂 LoRA，自己改图也要遵守 |
| 图生图加不出新元素 | denoise 太低（<0.5）。要凭空长东西用 0.55–0.65，或者改用 t2i + layout |
| `-DepthMap` 和 `-ColorMap` 一起给，后者不生效 | 两个映射必须各自一个 `LoadImage`；脚本已分开接线，自己改节点图别合并 |
| tool 里所有调用都报「找不到脚本」 | `workspaceDir` / `scriptPath` 没指到 `moss-gen.ps1` |
| 改了 JS 源码不生效 | 宿主在挂载时 import 一次，ESM 缓存进程内有效——重启桌面版 |

---

## 10. 目录

```
.
├── index.js                 # DSH 插件：五个 moss_* 工具
├── lib/ps.js                # 子进程封装（pwsh 定位、行流、settle、png 收集）
├── cordis.patch.yml         # bundle 层
├── scripts/
│   ├── moss-gen.ps1         # 唯一真相源：ComfyUI 工作流图
│   └── moss-inpaint.ps1     # 掩码重绘
├── examples/
│   ├── layout-poster.json   # 多块文字 + bbox
│   └── recipes.local.json   # 本地配方覆盖示例
└── docs/
    ├── parameters.md        # 全参数表
    └── troubleshooting.md   # 排障细则
```

---

## 11. 许可

本仓库代码 MIT（见 [LICENSE](LICENSE)）。权重、ComfyUI 与各项目名不在 MIT 范围内，见 [NOTICE.md](NOTICE.md)。

发布前记得把 `LICENSE` 里的 `<YOUR NAME>` 与 `package.json` 的 `repository` 字段填成你自己的。
