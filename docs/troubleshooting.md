# 排障

## 先跑这三个

```powershell
.\scripts\moss-gen.ps1 -Action status   # 服务在不在、显存多少、权重装没装
.\scripts\moss-gen.ps1 -Action probe    # 依赖的节点在不在
.\scripts\moss-gen.ps1 -Action models   # 文件名对不对
```

`probe` 会逐个报 `OK` / `MISS`。`MISS` 基本就是 ComfyUI 版本太低或缺自定义节点，不用往下猜。

---

## 启动与服务

### `ComfyUI python not found`

```
Set COMFY_ROOT (or COMFY_PY) to your ComfyUI install directory.
```

脚本按 `COMFY_ROOT\venv\Scripts\python.exe` 找解释器。venv 不在默认位置就显式给 `COMFY_PY`。

### `ComfyUI did NOT become ready`

脚本会打印日志尾部。常见原因：

- 首次启动要加载 NVFP4 权重，1–4 分钟正常；
- `comfy_kitchen` 的 CUDA 后端要求 torch cu130，cu128 下融合算子被禁用，日志里会出现 `disabled: True`；
- 显存不够：status 里 `vram_free` 小于权重体积时必然失败。

### `Another service is holding port 7860`

另一个占显卡的服务还活着。停掉它，或者确认显存够（`-Force` 强行启动，两个进程会互相抢显存）。

### 端口不是 8188

设 `COMFY_PORT`。脚本里所有请求都从 `$ComfyPort` 拼 `BaseUrl`，改环境变量即可。

---

## 生成结果不对

### 整幅彩色雪花

几乎只有一个原因：`-Shift` 传了非 0 值，或者节点图里插了 `ModelSamplingSD3`。

MOSS 的 sigma 曲线是内置的，额外 shift 会把噪声水平推歪。

### 满幅半调 / 点阵网格

两种可能：

1. 8 步 DMD LoRA 配了 20 步以上的 tile 或控制运行。DMD 是 8 步蒸馏，不能跟高步数控制栈混用。控制模式下脚本会自动让 LoRA 槽给适配器——手动改节点图时别自己挂回去。
2. tile 引导图分辨率太低。适配器期待 latent 分辨率的引导，脚本会先 `ImageScale` 到画布尺寸；自己接线时漏了这一步就会出网格。

### 中文提示词收到一堆 `?`

Windows PowerShell 5.1 的 `Invoke-RestMethod -Body <string>` 按 ISO-8859-1 编码，每个汉字变成一个 `?`。

脚本已改成显式发字节：

```powershell
$bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
Invoke-RestMethod -Uri "$BaseUrl/prompt" -Method Post -Body $bytes -ContentType 'application/json; charset=utf-8'
```

自己新写提交代码时照抄这两行。

### 画进去的文字被截断 / 多了字

- 单块文字尽量短，块多了就拆；
- 引号后别紧跟标点，标点会被当正文；
- 画面里 3 块以上文字一律改用 `-Layout` 逐块给 `text`，否则模型会自己补内容。

### 图生图加不出新元素

`-Denoise` 低于 0.50 时模型只会改细节，不会凭空造东西。要长出新物体用 0.55–0.65；要精确按位置长，用 t2i + `-Layout`（低 denoise 下 layout 也造不出新元素）。

---

## 参考图编辑

### `edit LoRA not found`

`-EditLora` 是相对 `models\loras` 的文件名，不是绝对路径。先 `-Action models` 看实际文件名。

### 改了画面其它地方

参考图越多越压住指令。`-ExtraRef` 只适合锁角色，不适合换场景。整身换装 + 复杂新场景改用 `gen -InitImage -Denoise 0.6~0.7`。

### 改不动整块内容

edit 是逐像素保留式修改，删不掉一大块。要整块拿掉用 `moss-inpaint.ps1`（潜空间掩码）。

---

## 插件侧

### 所有工具都报「找不到脚本」

```
找不到脚本：<path>\moss-gen.ps1
```

`workspaceDir` 或 `scriptPath` 没指对。插件按这个顺序找：

1. `scriptPath`（绝对路径，最高优先级）
2. `<workspaceDir>\moss-gen.ps1`
3. `<workspaceDir>\scripts\moss-gen.ps1`

### 改了 index.js 不生效

宿主在挂载时 import 一次源码，ESM 缓存按 URL 进程内有效。重载配置树不会重新 import——**重启桌面版**。

### 没有进度条，只有最终结果

宿主没提供 job 服务（会话预设没带 jobs）。插件会自动退回同步执行，出图与路径照常，只是没有进度条。

### 生成一直 pending

`-Action start` 启动的 python 进程继承了 PowerShell 的 stdout 管道，Node 的 `close` 事件永远不触发。插件靠 `settleOn` 正则（`ComfyUI READY.` 等终结行）后加宽限期强杀。自己写封装时别忘了这一层。

---

## 输出

### 图存在但找不到路径

`moss-gen.ps1` 最后一行打印绝对路径。插件从 stdout 里收集 `.png` 行，找不到就报「未在输出里找到 png 路径」——这时看脚本的完整 stdout，通常是 `-OutDir` 指向了别处。

### 文件名冲突

`<summary>_<NNN>.png` 自动自增，不会覆盖。summary 里的非法文件名字符会被替换成 `_`。
