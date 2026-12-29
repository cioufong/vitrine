# Vitrine

[English](README.md) · **繁體中文** · [简体中文](README.zh-Hans.md) · [日本語](README.ja.md)
> 本文譯自[英文版](README.md)，內容如有出入以英文版為準。

[![CI](https://github.com/cioufong/vitrine/actions/workflows/ci.yml/badge.svg)](https://github.com/cioufong/vitrine/actions/workflows/ci.yml)

**免費、開源的 Apple Silicon 虛擬機器，你和你的 AI agent 都能操作——
支援 macOS、Linux 和 Windows。**

Vitrine 以原生速度在 Apple 的 Virtualization.framework 上執行虛擬機器（macOS 與 Linux 客體系統），
Apple 框架做不到的部分（Windows 11、x86_64 模擬）則交給 QEMU。採用 Apache-2.0 授權。

- **給 AI agent**：`vitrinectl mcp` 是一個 [Model Context Protocol](docs/mcp.md) 伺服器。agent 可以
  用無人值守安裝建立 Windows 11 或 Linux 虛擬機器（在 macOS 27 主機上也能建立 macOS），接著
  觀看它的畫面、點按、以任何語言輸入文字、透過客體系統 agent（或 SSH）執行指令與複製檔案，還能為它拍快照或複製：
  一台乾淨的機器，可以拿來測試 App、重現 bug，或讓 agent 在裡面工作，而不是直接在你的 Mac 上動手。
  一切都在本機執行，不會傳到任何雲端服務。
- **給你**：那些別人要付費才有的整合功能：客體系統的 App 以一般視窗出現在你的桌面上（無縫模式）、
  共享剪貼板、共享資料夾、即時快照、休眠／繼續執行，以及一鍵安裝。

![Windows 11 的記事本、檔案總管和小算盤以獨立視窗顯示在 Mac 上，旁邊是 Vitrine 的控制中心](docs/images/seamless-windows.png)

> 狀態：v0.3，積極開發中。請參閱[目前可用的功能](#what-works-today)（附日期的測試結果
> 見 [docs/verification.md](docs/verification.md)）以及[開發藍圖](#roadmap)。

### 下載

從[最新版本](https://github.com/cioufong/vitrine/releases/latest)下載 `Vitrine-<version>.zip`，
解壓縮後把 `Vitrine.app` 移到「應用程式」資料夾。這個 App 採 ad-hoc 簽署，目前尚未經過公證，所以
macOS 會阻擋第一次啟動；而在 macOS 15 及更新版本上，按右鍵 ▸「打開」已經無法繞過這個限制：
請先開啟 Vitrine 一次，然後前往 **系統設定 ▸ 隱私權與安全性**，往下捲動並按一下
**強制打開**（或執行 `xattr -dr com.apple.quarantine /Applications/Vitrine.app`）。這個 App 的
命令列工具兼 MCP 伺服器是 `/Applications/Vitrine.app/Contents/MacOS/vitrinectl`。

也可以用 Homebrew 安裝，`vitrinectl` 會一併加到 PATH；第一次啟動仍須照上述方式允許。有新版本時
Vitrine 會提醒你（設定 ▸ 一般）。

```bash
brew install --cask cioufong/tap/vitrine
```

### 讓 agent 來操作

```bash
./scripts/build-cli.sh                                        # → .build/release/vitrinectl
claude mcp add vitrine -- "$PWD/.build/release/vitrinectl" mcp  # 或任何 MCP 用戶端，見 docs/mcp.md
```

接著你可以這樣要求，例如：*「建立一台叫 win-test 的 Windows 11 虛擬機器，等它設定完成，
在裡面安裝 7-Zip，並把它開啟時的畫面截圖下來。」* agent 會使用 `create_vm`、輪詢 `create_status`，
再透過 `exec`、`screenshot`、`click` 和 `type_text` 操作客體系統；沒有任何工具會回傳客體系統帳號的密碼，
檔案工具也會拒絕存取虛擬機器套件與其他受保護的位置，除非你允許（見 [docs/mcp.md](docs/mcp.md#security) 的安全性說明）。

## 重點功能

| 功能 | Vitrine 支援情況與需求 |
|---|---|
| 價格／授權 | 免費，Apache-2.0 |
| AI agent（MCP） | 建立（無人值守安裝 Debian 13、Ubuntu 26.04、Fedora 45、Windows 11、macOS）、複製、啟動／停止、截圖、讀取畫面文字、點按、輸入（美式鍵盤，或透過客體系統 agent 輸入任何字元）、執行指令與複製檔案（客體系統 agent 或 SSH）、斷線後仍繼續執行的長時間指令、斷線後可重新接回的終端機（`vitrinectl terminal`）、快照、隔離的沙盒——[docs/mcp.md](docs/mcp.md) |
| 無縫客體系統視窗 | macOS、Linux/X11 與 Windows 客體系統 agent |
| 一鍵安裝 macOS | macOS 27 自動佈建＋自動安裝 agent |
| 一鍵安裝 Linux 桌面 | 以雲端映像檔＋cloud-init 安裝 Debian 13、Ubuntu 26.04 LTS 與 Fedora 45（Xfce）|
| Windows 11 on Arm／x64 | QEMU＋HVF／實驗性 TCG 模擬 |
| 舊型 Mac（PowerPC） | 用你自己的光碟安裝 Mac OS 9 與 Mac OS X 10.4、10.5，以 QEMU 模擬：實驗性，尚未用這些系統測試過（只測過 Darwin 8，也就是 10.4 的開放原始碼核心）。沒有聲音、共享剪貼板與資料夾，也沒有無縫模式 |
| 快照 | 以 APFS 複製套件內的磁碟，可選擇一併保存記憶體狀態；請見下方的快照安全性 |
| 備份 | 將已關機的虛擬機器輸出成單一壓縮的 `.vitrinebackup` 檔案，可設定密碼；可在這台或另一台 Mac 上還原成新的虛擬機器。請見[備份與還原](#備份與還原) |
| 其他資料夾或磁碟 | 已關機的虛擬機器可以放在任何資料夾或外接 APFS 磁碟，也能搬回來。請見[把虛擬機器放在別處](#把虛擬機器放在別處) |
| 休眠／繼續執行 | VZ 與 QEMU，包含 Windows on Arm |
| 結束 App 時的行為 | 預設會讓執行中的虛擬機器休眠；失敗時會回報，而不是默默丟棄狀態 |
| 剪貼板 | macOS：文字、RTF、HTML、影像；Linux／Windows：文字與 PNG。透過 Vitrine agent 時，只有虛擬機器視窗（或其無縫模式視窗）在前景時才把 Mac 剪貼板傳給它，客體系統也只能在此時或失焦後 2 秒內改寫 Mac 剪貼板；密碼管理器標為隱藏或暫時的內容一律不分享。未由 Vitrine 安裝 agent 的 VZ 客體系統使用 VZ 的 SPICE 剪貼板，隨時都會共享；Vitrine 裝好 agent 後，下次從磁碟開機（不是從休眠繼續）才會移除 |
| 把檔案拖進虛擬機器 | macOS 與 Windows 客體系統；Linux 客體系統接收檔案仍在開發藍圖上 |
| 共享資料夾 | VZ 客體系統用 virtiofs；Windows 客體系統用 Samba |
| GPU | macOS 客體系統用 Metal。QEMU 上的 Arm（aarch64）Linux 客體系統可自行開啟 3D：OpenGL（virgl）與 Vulkan（Venus），影片編碼／解碼不加速。Virtualization.framework 上的 Linux 虛擬機器可用「移到 QEMU」（或 `vitrinectl convert`）改用 QEMU，會先建立快照。QEMU 上的 Windows 11 Arm 客體系統也可自行開啟 3D（實驗性）：經 DXMT 的 D3D11，不支援 D3D12。3D 驅動程式（utmapp 的 viogpu3d 0.6）在客體系統執行時透過「安裝 3D 驅動程式」或 `vitrinectl drivers <vm> --3d` 安裝；關閉 3D 時會自動移除。Windows 3D 虛擬機的畫面僅在使用 Vitrine Agent 0.5 或更新版本時才會跟隨視窗大小（採用驅動程式提供的最接近的模式）。在「組態」▸「硬體」▸「圖形」中開啟，或用 `vitrinectl set --3d on`；首次啟用時會下載執行環境（約 28 MB），變更時虛擬機必須先關機，且 3D 虛擬機無法休眠（關閉視窗時會關機，除非關閉動作設為「在背景保持執行」或「詢問要如何處理」；結束 Vitrine 時會關機）。3D 虛擬機以設定的解析度啟動，但 Windows 3D 虛擬機在安裝 3D 驅動程式後以 1024×768 啟動，Vitrine Agent 0.5 或更新版本連線後會切換到驅動程式提供的、最接近視窗大小的模式；要讓畫面跟隨視窗大小，請在 Linux 客體系統中安裝 spice-vdagent。其他客體系統使用 2D 顯示 |
| USB 直通 | QEMU 主機 USB；VZ 主機 USB 需要 macOS 27 和 Apple 的受限 entitlement |
| 客體系統 App 出現在 Mac Dock | Agent 的 App 目錄與 Dock 代理啟動器 |
| 虛擬機器視窗狀態列 | 由 agent 提供客體系統的 CPU、記憶體、磁碟、開機時間與 IP；網路線、剪貼板、調整顯示大小、相機、藍牙與 USB 的開關（顯示方式 ▸ 顯示狀態列（View ▸ Show Status Bar），⌘/） |
| 在客體系統中使用 Mac 相機 | Linux 客體系統：狀態列開關開啟時，agent 會把 Mac 的相機變成 v4l2loopback 網路攝影機；macOS 客體系統：agent 的 *Vitrine Camera* 延伸功能，需搭配團隊簽署的 agent；Windows 11 客體系統：Media Foundation 虛擬相機（[docs/camera.md](docs/camera.md)） |
| 在客體系統中使用 Mac 藍牙（實驗性） | Linux 客體系統會得到一個模擬的低功耗藍牙控制器（`hci0`），它的掃描、連線與 GATT 流量都經由 Mac 的藍牙進行（[docs/bluetooth.md](docs/bluetooth.md)） |
| 隔離 | 一個開關關閉與 Mac 的所有共享：剪貼板、資料夾、拖放檔案、USB、相機、麥克風、藍牙、無縫模式——[docs/networking.md](docs/networking.md#isolation) |
| 網路 | NAT、僅限主機、具名的虛擬機器互連網路、橋接（root 輔助程式）、TCP/UDP 連接埠轉送；透過虛擬機器專屬閘道使用專用 VPN（WireGuard）或代理（SOCKS5）、只允許指定網站，或離線——[docs/networking.md](docs/networking.md) |
| 磁碟格式 | ASIF（macOS 26 以上）或稀疏 raw |
| CLI | `vitrinectl` |

<a id="what-works-today"></a>
## 目前可用的功能

已在執行 macOS 27 的 M1 Max 上完成端對端驗證：

- **macOS 客體系統**：下載 IPSW → 安裝 → 第一次開機就建立你的帳號（不經過「設定輔助程式」）、
  啟用 SSH，Vitrine 自動安裝它的 agent；無縫模式提供清晰的 1:1 Retina 視窗、
  滑鼠、鍵盤（含快速鍵與合成文字）、雙向剪貼板；可從 Finder 把檔案拖到虛擬機器上
  （檔案會出現在客體系統的桌面）；休眠／繼續執行；APFS 快照。
- **Linux 客體系統（VZ）**：UEFI＋ISO 安裝、直接核心開機（自動解開 gzip 與 EFI-zboot 核心）、
  透過 cloud-init 一鍵安裝 **Debian 13、Ubuntu 26.04 與 Fedora 45（Xfce）**（使用者、SSH、桌面、自動登入、virtiofs 掛載）、
  以 Rosetta 執行 x86_64 二進位檔、序列主控台記錄。
- **QEMU 後端**：HVF 上的 aarch64 與 x86_64 模擬（TCG）、UEFI、NVMe、USB 安裝媒體、供 Windows 11
  使用的 TPM 2.0（swtpm）、App 內建 VNC 顯示並傳送原始 scancode、QMP 控制、透過遷移（migration）
  實現休眠／繼續執行（期間會熱拔除 USB 音訊，因此連 Windows on Arm 也能休眠）。
- **Windows 11 on Arm（QEMU＋HVF）**：以官方 26H2 ISO（build 26300.9457）驗證——
  完全無人值守安裝（帳號、自動登入、virtio 驅動程式、OpenSSH、Vitrine agent），agent
  在第一次登入時就連上；鍵盤（含 Unicode 文字）、焦點、視窗清單、畫面擷取與雙向
  剪貼板都通過 `vitrinectl agent probe`；休眠／繼續執行（6 GB RAM 映像，約 50 秒），以及從
  已安裝的磁碟冷開機。安裝過程在 ramfb 上進行；之後 Windows 改用 virtio-gpu（viogpudo），解析度
  1920×1080，Vitrine 會自行完成收尾（退出安裝媒體、刪除含有密碼的種子媒體、再開機一次）。
- **Windows 11 x64（TCG 模擬）**——實驗性。2026-10-18 記錄的驗收測試在 M1 Max 上
  以 1 小時 53 分鐘完成無人值守安裝，包含 SSH 與 agent。離線安裝與預先植入的 OpenSSH
  避開了先前在 OOBE／Windows Update 卡住的問題。完整的 x64 模擬仍比 Windows on Arm 慢得多；
  請見[實測結果](docs/benchmarks.md)。這些是該組態的記錄結果，並非對每一種 Windows ISO 或主機的驗收測試。
- **驗證**：哪些功能在全新安裝的 Debian、Windows 11 Arm 與 macOS 上測試過，
  在哪個日期、哪個 commit，以及顯示延遲和已知問題——[docs/verification.md](docs/verification.md)。
- **日常虛擬機器功能**：拋棄式模式（每次執行都從同一份磁碟開始）、擁有各自 MAC 與 DHCP 主機名稱的
  APFS 複製、NAT／僅限主機／可指定固定位址的具名虛擬機器互連網路／
  橋接（透過只需安裝一次的小型 root 輔助程式，以 root 執行前會先驗證其程式碼簽章）／無網路，兩種後端都支援 TCP 與 UDP 連接埠轉送
  （[docs/networking.md](docs/networking.md)）、
  共享資料夾（VZ 用 virtiofs、QEMU Linux 用 9p）、序列主控台（`vitrinectl console`，可寫成腳本）、
  QEMU GDB stub、透過 SSH 推送／拉取檔案、備份成單一檔案並從中還原、輸入 VMware、Parallels、VirtualBox、UTM 的虛擬機器與 OVA/OVF 套件（或單一 qcow2/VMDK/VHDX/VDI 磁碟）、
  用於自動化的 `vitrine://start|show|suspend|stop?vm=NAME` URL、虛擬機器執行時讓 Mac 保持喚醒，
  以及 x86_64 QEMU 客體系統使用 Microsoft 金鑰的 Secure Boot（已驗證 Debian 的已簽署 shim → GRUB；
  開啟 Secure Boot 的 Windows 尚未驗證）。
- **語言**：App 提供英文、繁體中文、簡體中文和日文介面，並依照「系統設定」中設定的語言顯示；
  新增語言的方式請見 [CONTRIBUTING.md](CONTRIBUTING.md#translations)。CLI 為英文。
- **AI agent（MCP）**：`vitrinectl mcp` 讓 MCP 用戶端能以無人值守安裝 Debian、Ubuntu、Fedora、
  Windows 11 或 macOS 的方式建立虛擬機器、複製它們、啟動與停止、看到它們的畫面或讀取畫面上的文字（在 Mac 上辨識）、輸入文字
  與點按（以虛擬機器自己的鍵盤和指標裝置進行，所以在登入畫面與安裝程式中也能用）、執行指令與
  複製檔案（有使用者登入時透過客體系統 agent，否則透過 SSH），以及拍快照——請見 [docs/mcp.md](docs/mcp.md)。美式鍵盤打不出來的文字
  （重音符號、中日韓文字、emoji）會經由客體系統 agent 輸入。目前已完全透過 MCP 端對端建立過的有：
  無介面的 Debian 13、Windows 11 Arm 與 macOS 27；Unicode 輸入已在 Debian Xfce 終端機、
  Windows PowerShell 與 macOS「終端機」中逐位元組核對（在 agent 不能打字時改由客體系統
  剪貼板貼上）（[驗證](docs/verification.md)）。
- **客體系統 agent**：macOS（Swift）、Linux/X11 與 Windows（共用一套 Go 程式碼）。Windows 使用 GDI 擷取
  與 `SendInput`；其 agent 預設會等待 virtio-serial。TCP 是需要明確指定、安全性較弱的
  相容性傳輸方式，不會自動作為客體系統 agent 的備援。

> **繼續執行需要 Mac 處於解鎖狀態。** Virtualization.framework 會用 Secure Enclave 金鑰加密已儲存的
> 虛擬機器記憶體，而 macOS 只有在你已登入且解鎖時才會釋出這把金鑰。在螢幕鎖定時嘗試繼續執行
> 會失敗；Vitrine 會保留已儲存的狀態，並請你解鎖後重試（或用 **捨棄休眠狀態（Discard Suspended State）**／
> `vitrinectl discard-state` 將它丟棄）。

## 無縫模式的運作方式

```
 guest (VM)                                           host (your Mac)
┌───────────────────────────┐  vsock (VZ) or     ┌──────────────────────────────────┐
│ Vitrine Agent              │  virtio-serial     │ AgentSession                     │
│  • one display stream     │ ─────────────────► │  • IOSurface framebuffer         │
│    (ScreenCaptureKit /    │  dirty rects       │ CoherenceController              │
│    X11 damage), no        │  window list       │  • one borderless NSWindow per   │
│    wallpaper/Dock/shadows │                    │    guest window, cropping the    │
│  • window geometry        │ ◄───────────────── │    shared surface (contentsRect) │
│  • input injection        │  pointer, keys,    │  • native host shadows & z-order │
│  • clipboard sync         │  focus, clipboard  │ DisplaySink keeps the guest at   │
└───────────────────────────┘                    │  host-screen resolution          │
                                                 └──────────────────────────────────┘
```

一條擷取串流供應所有視窗，因此無論開了多少個客體系統視窗，每次畫面更新都只是對共享 IOSurface 做一次
`memcpy`。（程式碼中把這項功能稱為 *Coherence*：`CoherenceController`、`--coherence`。）
設計與程式碼皆為無塵室（clean-room）實作——沒有檢視或使用任何專有程式碼。

## 系統需求

- Apple Silicon Mac，macOS 14 以上（建議 macOS 27：可自動設定 macOS 帳號、使用 ASIF 磁碟）
- 建置需要 Xcode 16 以上／Swift 6
- Windows／x86_64 客體系統需要：`brew install qemu swtpm`
- 舊型 Mac（PowerPC）需要：`brew install qemu`
- Windows 共享資料夾與從主機拖放檔案到客體系統需要：`brew install samba`
- Linux 無縫整合需要 X11 工作階段；不支援 Wayland。

## 建置與執行

```bash
git clone https://github.com/cioufong/vitrine && cd vitrine
./scripts/build-app.sh          # → dist/Vitrine.app（以 ad-hoc 簽署，含虛擬化 entitlement）
open dist/Vitrine.app
```

ad-hoc 建置不需要 Apple 帳號。VZ 自己的橋接網路、VZ USB 直通，以及 macOS
客體系統的相機，需要 Apple 核發給開發者團隊的 entitlement。若要啟用這些功能，請用你自己的團隊
簽署建置結果：見 [docs/signing.md](docs/signing.md)。

使用 **檔案 → 新增…（File → New…）**（即「安裝輔助程式」）：

- **下載 macOS**——你的 Mac 所支援的最新版本。
- **Debian 13**、**Ubuntu 26.04 LTS** 或 **Fedora 45 (Xfce)**——現成的桌面環境，自動完成設定。
- **Linux**——任何 arm64 安裝 ISO（Ubuntu、Fedora、Debian……）。
- **Windows 11**——選擇一個 Microsoft ISO；可選 Arm64（建議——x64 App 透過 Prism 執行）或
  x64（完整模擬，實驗性）。
- **舊型 Mac（PowerPC）**——實驗性：選擇你自己的 Mac OS 9 或 Mac OS X 10.4、10.5 光碟的映像檔（.iso、.cdr 或
  .toast）。要用單獨販售的版本：隨 Mac 附的光碟通常只能裝在那個機型上。Vitrine 無法要求這類系統關機，
  請在它自己的選單選擇「關機」。這些系統已經沒有安全性更新。

現成的 Linux 桌面會在第一次開機時下載套件，因此需要網路。在我們的測試中，Fedora 約需 3 分鐘、Ubuntu 約 7 分鐘、
Debian 約 13 分鐘。Ubuntu 或 Fedora 若中途被打斷，請在虛擬機器中執行 `sudo vitrine-install-desktop`。
這兩者不含網頁瀏覽器。Fedora 每個版本約支援 13 個月，要安裝下一版需先更新 Vitrine。不提供 GNOME：
它在 Ubuntu 與 Fedora 中只能在 Wayland 上執行，而 Vitrine 的 Linux agent 需要 X11 才能提供無縫模式、剪貼板與顯示大小調整。

要在 macOS 虛擬機器中使用無縫模式，請按一下虛擬機器視窗頂端橫幅中的 **允許…（Allow…）**（或選擇
*動作 ▸ 允許 Vitrine Agent 控制…（Actions ▸ Allow Vitrine Agent Control…）*）一次，並在虛擬機器內允許兩個提示
（「螢幕錄製」和「輔助使用」），然後按 **⌃⌘C**（或工具列按鈕）。由 `vitrinectl run` 執行的虛擬機器
則用 `vitrinectl agent permissions <vm>` 來詢問。在你這麼做之前，agent 不會要求任何權限，所以只從主機
操作的虛擬機器永遠不會顯示這些提示。Linux 與 Windows 的 agent 不需要任何權限：按 **⌃⌘C** 即可，
*動作 ▸ 結束無縫模式（Actions ▸ Exit Seamless Mode）*（或再按一次 ⌃⌘C）會讓虛擬機器視窗回來。

### 命令列

```bash
./scripts/build-cli.sh                                   # .build/release/vitrinectl
vitrinectl create dev --user me --password '…'            # macOS 虛擬機器
vitrinectl create-linux deb --distro debian-13 --user me --password '…'   # 或 ubuntu-26.04、fedora-45
vitrinectl create-linux alpine --iso alpine.iso           # 任何 Linux ISO（VZ）
vitrinectl create-windows win --iso Win11_Arm64.iso --user me --password '…'   # 無人值守安裝 Windows 11
vitrinectl create-oldmac tiger --iso Tiger.cdr --system osx  # PowerPC Mac，用你自己的光碟（實驗性）
vitrinectl disc tiger --insert Disc2.cdr                  # 更換光碟，執行中也可以；run --from-disc 從光碟啟動
vitrinectl set win --eject                                # 安裝完成後：卸除安裝媒體與種子媒體
vitrinectl agent probe win --editor Notepad               # 端對端 agent 檢查（QEMU 客體系統）
vitrinectl run dev [--gui] [--console]                    # Ctrl-C 關機
vitrinectl suspend dev                                    # 用 `run` 繼續執行（由 App 執行的虛擬機器也適用）
vitrinectl discard-state dev                              # 丟棄已儲存的記憶體，下次從磁碟開機
vitrinectl snapshot create dev clean-install
vitrinectl share add dev ~/Projects
vitrinectl exec dev 'uname -a'                            # 透過 SSH 在客體系統中執行指令
vitrinectl agent install dev
vitrinectl agent camera dev                               # 安裝客體系統的虛擬相機（Linux、Windows 11）
vitrinectl agent bluetooth dev                            # Linux 客體系統：安裝藍牙橋接（BlueZ、hci_uart）
vitrinectl agent permissions mac                          # macOS 客體系統：在其中詢問 agent 無縫模式所需的權限
vitrinectl screenshot win shot.png                        # 任何執行中的虛擬機器
vitrinectl keys deb --combo ctrl+alt+t; vitrinectl click deb 640 400
vitrinectl mcp                                            # 給 AI agent 用的 MCP 伺服器（docs/mcp.md）
vitrinectl set deb --disposable on                        # 丟棄每次執行的變更
vitrinectl port add deb 2222:22                           # 把主機 127.0.0.1:2222 轉送到客體系統的 SSH
vitrinectl network create lab; vitrinectl set deb --network network:lab   # 虛擬機器互連網路
vitrinectl set deb --network bridged:en0                  # 在區域網路上擁有自己的位址（docs/networking.md）
vitrinectl set deb --network allow:example.com,*.example.org   # 只有這些網站；或 offline
vitrinectl set deb --isolated on                          # 不與 Mac 共享任何內容（剪貼板、資料夾、USB、相機等）
vitrinectl set deb --network wireguard:~/tokyo.conf --time-zone Asia/Tokyo   # 專用 VPN；或 socks5:HOST:PORT
vitrinectl push deb ./notes /home/me/notes                # 複製進去（pull 則是複製出來）
vitrinectl console deb                                    # 序列主控台；Ctrl-] 中斷連接
vitrinectl export deb ~/Desktop/deb.vitrinebackup         # 備份已關機的虛擬機器；會詢問密碼
vitrinectl import ~/Desktop/deb.vitrinebackup --name deb2 # 還原成新的虛擬機器
vitrinectl move deb --to /Volumes/T7/VMs                  # 放到外接磁碟；--to library 可搬回來
vitrinectl import old.utm                                 # 或 .vmwarevm/.pvm/.vbox/.ova，或 .qcow2/.vmdk/.vhdx/.vdi 磁碟
open 'vitrine://start?vm=deb'                             # 從腳本 start/show/suspend/stop
vitrinectl list
```

### 快照安全性

可寫入的磁碟必須是一般檔案，並以虛擬機器套件內的安全路徑參照。快照與複製在做出任何變更之前，
會拒絕外部的可寫入磁碟、上層目錄遍歷（parent traversal）與符號連結別名。請先把這些磁碟移入套件，
或改以唯讀方式連接。外部的唯讀媒體只會被參照、不會被擷取；請讓它們留在原本的位置保持可用。暫停中的虛擬機器
無法複製（它的磁碟只有搭配保存的記憶體才一致）：請先將它關機。

還原快照時，會在取代虛擬機器狀態之前檢查其 manifest、必要的磁碟與已儲存記憶體的中繼資料。
不完整的舊版快照會被拒絕。帶有可寫入熱插拔 USB 媒體或主機 USB 裝置的已儲存狀態
無法安全地拍快照；請在儲存前關機或卸除這些裝置。
共享的主機資料夾不在快照範圍內，永遠不會被回復。

如果還原及其回復都失敗，Vitrine 會保留原始備份、回報它們的復原目錄，並在該工作區復原之前
阻止虛擬機器啟動與再次還原。在復原其中的檔案之前，絕對不要刪除保留下來的 `.restore-*` 目錄。

舊版 Vitrine 寫入的 `config.json` 會以預設值補上之後新增的設定並正常載入。無法讀取的設定檔（已損壞，
或來自較新的 Vitrine，例如本版不認得的網路模式）會保持原樣，並且仍會列在 App 與 `vitrinectl list` 中，
標示為無法讀取並附上原因。

### 備份與還原

備份是單一壓縮檔，由已關機（不是休眠）的虛擬機器產生：

- 在 App 中：在控制中心的虛擬機器選單中選擇 **輸出…**，再選擇檔案並設定密碼。要還原時，選擇 **檔案 ▸ 輸入…**，
  或在 Finder 中打開 `.vitrinebackup` 檔案。
- 在命令列：使用 `vitrinectl export <虛擬機器> <檔案>` 與 `vitrinectl import <檔案> [--name 名稱]`。在終端機中執行時，
  兩者都會詢問密碼；腳本則以 `--password-stdin` 傳入。腳本沒有使用這個選項時，只會顯示一則警告，
  產生的備份沒有密碼保護。

存放虛擬機器的磁碟是 APFS 格式且可用空間超過 5 GB 時，Vitrine 會先以 APFS 複製虛擬機器的檔案，因此寫入備份時，
虛擬機器就可以再次啟動；否則虛擬機器會保持鎖定，直到檔案寫入完成。備份會先完整讀回並檢查，
之後才會取得正式的檔名；既有的檔案永遠不會被取代。存放虛擬機器的磁碟會一直保留至少 5 GB 的可用空間。
輸出時如果遭到強制結束或停電，備份的資料夾中可能會留下隱藏的 `.<名稱>.partial-…` 檔案；一小時後再輸出到該資料夾時就會移除，也可以自行刪除。

**密碼** 可以不設，設定時至少要有 8 個字元。忘記的密碼無法找回：沒有密碼，任何人都無法還原此備份。沒有設定密碼時，
任何取得檔案的人都能讀取虛擬機器磁碟上的所有內容，以及客體系統帳號的密碼（如果 Vitrine 有儲存）。每份備份也會記載
虛擬機器共享了這台 Mac 的哪些資料夾，以及它使用了哪些套件以外的檔案；有設定密碼時，只有知道密碼的人才能讀取這些資訊。

**備份不包含**：快照、休眠時儲存的記憶體、共享資料夾的內容，以及虛擬機器套件以外的檔案，例如安裝用的 ISO。
目前只有完整備份，每次輸出都會寫入整台虛擬機器。

**還原一律會建立新的虛擬機器**，不會取代現有的虛擬機器。如果原本的虛擬機器還在，新的虛擬機器會像複製時一樣取得自己的
識別資訊（id、MAC 位址、機器識別碼），客體系統可能會把它當成另一台電腦，而且如果客體系統的網路設定指定了原本的 MAC 位址，
更改設定之前可能沒有網路；否則會沿用原本的識別資訊。有些設定不會沿用，
Vitrine 會在還原後逐一列出：共享資料夾、套件以外的檔案、具名網路與橋接網路、不只對這台 Mac 開放的連接埠轉送、麥克風、
隨 Vitrine 啟動、不詢問就連接新的 USB 裝置，以及 GDB 連接埠。具名網路會改為共享網路（NAT）；如果無法確定原本的網路能連上網際網路，
則改為沒有網路，此時所有連接埠轉送也都會移除。CPU 數量與記憶體會減少到這台 Mac 所擁有的數量。

**請只還原你信任的人所提供的備份。** 還原的虛擬機器會執行備份中的任何內容。如果剪貼板共享原本已開啟，便會保持開啟：
虛擬機器視窗位於最前面時，客體系統可以讀取你在這台 Mac 上拷貝的內容，直到你在「組態」▸「選項」中關閉「共享剪貼板」。
3D 加速也會保持開啟，讓客體系統可以接觸到這台 Mac 上更多的圖形軟體，直到你在「組態」▸「硬體」▸「圖形」中將它關閉。

哪些已用真實的虛擬機器驗證、哪些沒有，請見 [docs/verification.md](docs/verification.md)（英文）。

### 把虛擬機器放在別處

已關機的虛擬機器可以放在其他資料夾或外接磁碟：在控制中心的虛擬機器選單選擇 **搬到…**，或執行
`vitrinectl move <虛擬機器> --to <資料夾>`。選擇 **搬回虛擬機器庫…** 或使用 `--to library` 就能搬回來。
名稱、識別資訊、快照和設定都不變，使用方式也一樣；AI 代理可以照常使用，但不能搬移虛擬機器。

- **磁碟** 必須是 APFS 格式，並直接連接這台 Mac。網路資料夾、會與雲端同步的資料夾和其他格式的磁碟都不接受。
  「磁碟工具程式」可以把磁碟格式化為 APFS，但會清除磁碟上的內容。
- **原本那份會移到** 它所在磁碟的垃圾桶，而且是在複本寫完並完整讀回檢查之後。搬到另一個磁碟時，清空垃圾桶之前它仍會佔用空間。
  搬移如果被取消、強制結束或遇到停電，虛擬機器會留在原處，或是完成搬移；Vitrine 下次執行時會收拾乾淨。
- **磁碟沒有接上時**，虛擬機器會變暗並顯示磁碟名稱。如果在虛擬機器執行中拔掉磁碟，Vitrine 會在幾秒內把它關掉，
  還沒儲存的內容會遺失：請先關機並退出磁碟。
- **拿到磁碟的人** 都能讀取上面的虛擬機器和它的帳號密碼，除非磁碟有加密。搬到沒有加密的磁碟之前，Vitrine 會先提醒。
- **磁碟再也找不回來時**：在虛擬機器選單選擇 *從虛擬機器庫移除…*，或執行 `vitrinectl forget <虛擬機器>`，就會從虛擬機器庫移除，
  不會動到任何磁碟。要找回來，請在 Finder 中把它的 `.vitrinevm` 資料夾移進虛擬機器庫；要在另一台 Mac 使用，也是同樣的做法。

### 測試

```bash
swift test                     # 單元測試（協定、framebuffer、無縫視窗管線、QEMU 參數……），
                               # 對腳本化客體系統執行 agent probe，macOS 輸入注入只記錄、不實際送出
python3 scripts/tests/lifecycle-integrity.py "$(swift build -c release --show-bin-path)/vitrinectl"
                               # 拋棄式 CLI 套件＋合成 QMP 故障復原；請先建置 release
./scripts/smoke-linux.sh       # 在 Virtualization.framework 上開機 Alpine
./scripts/smoke-qemu.sh        # 在 QEMU/HVF 上開機 Alpine，休眠後再繼續執行
ARCH=x86_64 ./scripts/smoke-qemu.sh   # 同上，改用 x86_64 模擬
./scripts/tests/ninep-share-e2e.sh     # QEMU Linux：序列主控台登入、9p 共享資料夾、GDB stub
./scripts/tests/network-qemu-e2e.sh    # QEMU Linux：連接埠轉送、NAT 下可連網際網路、僅限主機時不可
./scripts/tests/secureboot-e2e.sh      # x86_64 QEMU：拒絕未簽署的載入程式，Debian 的已簽署 shim 可開機
./scripts/tests/automation-qemu-e2e.sh # QEMU：透過 QMP 截圖、輸入與點按
python3 scripts/tests/mcp-e2e.py "$(swift build --show-bin-path)/vitrinectl" <vm>  # 對執行中的桌面虛擬機器測試 MCP
python3 scripts/tests/mcp-create-e2e.py "$(swift build --show-bin-path)/vitrinectl" <new-vm>  # MCP 建立、複製、快照
python3 scripts/tests/mcp-unicode-e2e.py "$(swift build --show-bin-path)/vitrinectl" <vm> [linux|windows|macos]  # 非美式鍵盤輸入
open dist/Vitrine.app --args --coherence-demo   # 對合成客體系統測試無縫模式
```

cloud-init YAML 測試需要 Python 3 與 PyYAML（CI 固定使用 6.0.3）。GUI 整合測試需要
作用中的顯示器，沒有顯示器時會明確略過。Socket、Samba 與 ISO 掛載整合測試需要
對應的本機權限／工具；如果沙箱阻擋了這些資源，請在一般的本機 shell 中執行。CLI 生命週期執行器
與 agent probe 測試只使用暫時的假資料虛擬機器和腳本化 agent；它們從不會開機任何客體系統。

## 專案結構

| 路徑 | 內容 |
|---|---|
| `Sources/VitrineCore` | 虛擬機器組態、套件、ASIF/raw 磁碟、APFS 快照與複製、核心解包、客體系統網路查詢 |
| `Sources/VitrineVZ` | Virtualization.framework 後端、macOS 安裝程式、雲端映像檔 Linux 安裝程式、agent 安裝程式、虛擬機器控制器 |
| `Sources/VitrineQEMU` | QEMU 後端：參數產生器、QMP、VNC 用戶端＋顯示視圖、swtpm、Windows 建立 |
| `Sources/VitrineAgentProtocol` | 主機⇄客體系統傳輸協定、通道、剪貼板同步 |
| `Sources/VitrineAgentHost` | Agent 工作階段、IOSurface framebuffer、無縫視窗、相機擷取、模擬的低功耗藍牙控制器 |
| `Sources/VitrineNet` | 兩種後端與橋接輔助程式共用的 vmnet 介面與 frame socket |
| `Sources/vitrine-bridged` | 提供橋接網路的 root LaunchDaemon（依需求安裝） |
| `Sources/VitrineApp` | SwiftUI App（控制中心、安裝輔助程式、組態）；UI 字串位於 `Resources/Localizable.xcstrings` |
| `Sources/vitrinectl` | CLI |
| `guest/macos-agent` | macOS 客體系統 agent（`VitrineAgent.app`） |
| `guest/macos-camera-extension` | 供 macOS 客體系統使用的 *Vitrine Camera* CoreMediaIO 延伸功能（位於 `VitrineAgent.app` 內） |
| `guest/linux-agent` | Linux（X11）與 Windows（Win32）客體系統 agent，Go；`btbridge` 是 root 藍牙橋接 |
| `guest/windows-camera` | 供 Windows 11 客體系統使用的 *Vitrine Camera* Media Foundation 媒體來源（C++，以 zig 建置） |
| `docs/` | 研究筆記、效能測試、驗證矩陣、網路、相機、藍牙、簽署、MCP、Linux GPU 開發藍圖 |

<a id="roadmap"></a>
## 開發藍圖

- Windows x64 模擬：提升速度，並在更多主機／ISO 組態上重複驗收；
  「安裝一次」範本以及在主機上套用 install.wim，仍是未來可能的工作。
- Windows：與視窗或無縫畫面完全相符的解析度。開啟 3D 時，Windows 會從驅動程式的標準模式
  （640×480 … 5120×2160）中選擇最接近的一個；其他尺寸需要支援自訂模式的驅動程式，
  未開啟 3D 時解析度還不會跟隨。另外還有：比 USB 大量儲存裝置更快的安裝
  媒體；在開啟 Secure Boot 的情況下進行 Windows 驗收。
- Arm 客體系統的 Secure Boot（Homebrew 的 QEMU 沒有附帶支援 Secure Boot 的 Arm 韌體），以及填入內容的
  撤銷清單（dbx；目前為空）。
- 在 M4 及更新的 Mac 上，讓 Linux 與 Windows 客體系統使用 Apple 的 Scalable Matrix Extension（SME），
  用於本機 AI 推論等大量矩陣運算。Virtualization.framework 與 QEMU 能否提供，仍待確認。
- 無縫模式中的客體系統選單列；從客體系統把檔案拖到主機。
- 網路：在更多台 Mac 上透過已安裝的 root 輔助程式測試橋接執行。
- 更廣泛的 USB 直通驗收測試；VZ 實體 USB 與 VZ 自己的橋接網路需要
  受限的 entitlement，因此只能在團隊簽署的建置中運作（[docs/signing.md](docs/signing.md)）。
- 在 Windows 11 上測試 Windows 客體系統相機；以團隊簽署的 agent 端對端測試 macOS 客體系統相機。
- 藍牙：客體系統端的廣播與周邊裝置角色、L2CAP 通道、測試更多裝置。
- 加密的虛擬機器磁碟：直接加密虛擬磁碟，停止中的虛擬機器磁碟無法讀取，解鎖前也無法啟動。
  試過每台虛擬機器一個加密的 APFS 容器，但 Mac 磁碟寫滿時可能整個毀損，因此放棄（[#4](https://github.com/cioufong/vitrine/issues/4)）。
- Linux 客體系統：接收拖放到虛擬機器視窗的檔案（macOS 與 Windows 客體系統已支援）。
- AI agent（MCP）：透過無障礙樹（Linux 的 AT-SPI、Windows 的 UI Automation）
  讀取客體系統畫面上的控制項。
- 錄製與重播：記錄客體系統中的一連串點擊與按鍵，並以腳本重播。
- 發佈：Developer ID 簽署與公證，之後可從 App 內安裝更新。
- Linux 客體系統：Wayland 工作階段下的無縫模式（目前需要 X11）；剪貼板支援 RTF 與 HTML（macOS 客體系統已支援）。
- 備份：增量備份、排程備份，以及輸出快照（目前已可輸出整台虛擬機器）。
- 舊型 Mac（[#39](https://github.com/cioufong/vitrine/issues/39)）：用真正的 Mac OS 9 與 Mac OS X 光碟測試、
  聲音，以及讓其中的 App 各自顯示為視窗。
- 輸出成其他格式，與輸入功能相對應。
- 所有客體系統類型都支援範本，不只 Windows：安裝一次，建立多台。
- 登入時自動啟動虛擬機器，以及排程啟動與停止。
- 每台虛擬機器的 CPU、記憶體與磁碟資源上限與警示；目前狀態列只顯示用量。

## 授權

Apache License 2.0。請見 [LICENSE](LICENSE)。QEMU（GPL）僅作為獨立程式使用，不會隨 Vitrine
一起散布，也不會連結進 Vitrine。內附的客體系統 agent 包含採 BSD 授權的第三方 Go 套件；
請見 [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES)。

Vitrine 是獨立專案，與 Apple、Parallels、Microsoft 或 UTM 專案均無關聯，也未獲其背書或贊助；
產品名稱為其各自擁有者的商標，僅用於說明相容性。
