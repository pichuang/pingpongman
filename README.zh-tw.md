# pingpongman

[![CI](https://github.com/pichuang/pingpongman/actions/workflows/ci.yml/badge.svg)](https://github.com/pichuang/pingpongman/actions/workflows/ci.yml)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/pichuang/pingpongman/badge)](https://scorecard.dev/viewer/?uri=github.com/pichuang/pingpongman)

以**單一 PowerShell 檔案**即時監控 ICMP、TCP、HTTP、HTTPS 與 DNS。
本專案由 [upa/deadman](https://github.com/upa/deadman) 的 Python 版本移植，
採 MIT 授權。執行時只使用 PowerShell 內建指令與系統 .NET API，
不需要額外模組、外部執行檔、編譯輔助程式、背景工作或第三方執行階段相依套件。

[English documentation](README.md)。本頁提供繁體中文說明；程式、終端介面與 `-Help` 仍維持 ASCII 英文。

## Python 版

Python 版可在 macOS／Linux 執行。兩版採用相同的原生探測設定格式，均支援 `expect=fail`；
中繼探測（relay）僅 Python 版支援。

```sh
python3 python/pingpongman -s 50 python/pingpongman.conf
```

[英文說明](python/README.md) · [繁體中文說明](python/README.zh-TW.md)

## 快速開始

從 [GitHub 倉庫](https://github.com/pichuang/pingpongman) 取得程式；
已發布版本可在 [Releases](https://github.com/pichuang/pingpongman/releases) 查看。
確認下載版本內的實際檔名：歷史版本仍可能使用舊名稱。
使用者只需下載並複製 **[pingpongman.ps1](pingpongman.ps1)** 到目的機器。
用文字編輯器開啟，搜尋 **`Setting`**，修改腳本參數後方
`$script:EmbeddedConfig` 區塊內的目標列，儲存同一個檔案，
再從互動式 PowerShell 終端執行：

```powershell
.\pingpongman.ps1
.\pingpongman.ps1 -Sync
.\pingpongman.ps1 -Interval 1 -Timeout 3 -Scale 20 -LogDir .\logs
.\pingpongman.ps1 -Help
```

**不需要下載 `.conf`。** `Setting` 區塊已內含選用 `pingpongman.conf` 範例的完整目標與說明註解，
包括 Blackair 成功範例與故意失敗的範例。
只有偏好獨立設定檔時，才加上 `-ConfigFile .\pingpongman.conf`，明確取代內嵌目標。
程式**不會**自動讀取同目錄的設定檔；不傳此參數就只使用內嵌內容。
請遵循組織的執行原則，程式不要求變更 execution policy。

## 執行需求與 Windows 驗證範圍

- Windows PowerShell **5.1** 搭配 **.NET Framework 4.7.2 以上**，建議 4.8；
  或使用作業系統正式支援的 **PowerShell 7+** 版本。
- 互動式 `powershell.exe` 或 `pwsh` 終端，例如傳統 conhost、Windows Terminal、
  VS Code terminal。不支援 PowerShell ISE 或重新導向的輸入／輸出，遇到時會明確報錯。
- 可正常使用的 DNS、網路路由、受信任的 HTTPS 根憑證與系統 TLS 設定。
  防火牆及 ICMP 權限可能造成探測失敗。
- 一般 TCP／HTTP 探測不需要系統管理員權限。

| 環境 | 覆蓋範圍／前置需求 |
|---|---|
| Windows 10／Windows 11 | 目標使用環境，仍需實機終端驗證 |
| Windows Server 2016 | 確認 Windows PowerShell 5.1 與 .NET 前置需求，仍需實機驗證 |
| Windows Server 2012 | 先安裝 WMF 5.1 與受支援的 .NET Framework，仍需實機驗證 |
| Windows Server 2022／2025 | CI 自動執行 Windows PowerShell 5.1 與 PowerShell 7 的 Pester 測試 |
| macOS／Linux 搭配 PowerShell 7 | 使用相同 .NET 探測與終端 API，不代表已驗證舊版 Windows |

Server 2022／2025 的 CI **不能取代** Windows 10／11／Server 2012／2016 實機及終端測試。
各 PowerShell 7 版本另有自身的作業系統支援範圍，本專案不會延長其支援。
舊系統連線至現代 HTTPS 站台仍需適當修補與 TLS 設定；使用 `cert=verify` 時也需要適當的根憑證。

### 避免終端亂碼

程式原始碼、說明與終端介面均為可列印的 ASCII 英文。
RTT 歷史使用數字 `1..8` 而非 Unicode 方塊；
不需要執行 `chcp`、變更字型、修改編碼或啟用 ANSI。
程式不變更終端色彩與編碼，只會在執行期間調整 Windows 游標可見性與 Ctrl+C 處理，
並在 `finally` 還原原始狀態。

## 監控目標

內嵌清單與選用設定均以 `ifconfig.blackair.io` 作為 ICMP、TCP、HTTP、HTTPS 的範例端點：

```text
blackair-icmp  ifconfig.blackair.io
blackair-tcp   ifconfig.blackair.io via=tcp port=443
blackair-http  ifconfig.blackair.io/,200 via=http port=80
blackair-https ifconfig.blackair.io via=https port=443 cert=verify
blackair-https ifconfig.blackair.io/ip,. via=https port=443 cert=verify
```

兩列 HTTPS 分別檢查 TLS 交握與 `/ip` 回應是否含有 IPv4 位址常見的句點。
公開服務的行為與各環境的網路政策可能不同，自動測試不依賴這些端點。

### 故意失敗的範例

內嵌與選用設定也會啟用以下目標，方便比較正常與失敗的執行結果：

```text
fail-dns  1.1.1.1 via=dns port=53 no-such-host.invalid,*
fail-port ifconfig.blackair.io via=tcp port=81
```

| 目標 | 預期失敗原因 | 修正方式 |
|---|---|---|
| `fail-dns` | 保留網域 `.invalid` 不會有 A 記錄 | 改查真實名稱，並選用 UDP／TCP 都可連線的解析器 |
| `fail-port` | 故意使用不同於正常 TCP 範例 443 的連接埠 81；未監聽時可能拒絕連線，防火牆也可能導致逾時 | 改成實際服務連接埠，例如 443，並檢查服務監聽、路由與防火牆 |

公開連接埠不保證永遠關閉。這些範例展示執行時探測失敗（`X`），不妨礙其他目標繼續監控。

執行時探測失敗與**設定格式錯誤**不同。
例如 `bad-port localhost via=tcp port=70000` 會讓程式停止啟動，並顯示來源及行號；
這類錯誤設定並未啟用在預設範例中。

### 設定語法

內嵌與獨立設定檔使用同一個嚴格解析器，欄位以空格或 Tab 分隔：

| 協定 | 寫法 | 成功條件 |
|---|---|---|
| ICMP | `name HOST` | 收到 echo reply |
| TCP | `name HOST via=tcp port=N` | TCP 連線成功 |
| HTTP | `name HOST/PATH,CODE via=http port=N` | GET 回傳指定狀態碼 `CODE`（100..599） |
| HTTPS | `name HOST via=https port=N [cert=verify\|skip] [SNI]` | TLS 交握成功 |
| HTTPS | `name HOST/PATH,TEXT via=https port=N [cert=verify\|skip] [SNI]` | GET 回傳 200 且本文包含 `TEXT`（區分大小寫） |
| DNS | `name HOST via=dns port=N NAME,PREFIX` | UDP 與 TCP 均回傳 A 記錄，每筆都符合前綴；`*` 接受任意非空 A 答案 |

- 非 ICMP 探測必須明寫 `port=N`（1..65535）；ICMP 不寫 `via=`。
  帶 URL scheme、缺少連接埠或使用 `via=icmp` 均會報錯並附來源及行號。
- 位址之後，選項與單一位置參數（HTTPS 的 SNI 或 DNS 的 `NAME,PREFIX`）順序不限。
  HTTP／HTTPS 以第一個 `/` 切出路徑，再以路徑後第一個逗號切出預期值。
  IPv6 位址加路徑時使用方括號，例如 `[2001:db8::1]/health,200`。
- HTTPS 預設 `cert=skip`，不驗證伺服器身分；`cert=verify` 要求憑證可信，
  且名稱符合 `SNI`（未指定時用 `HOST`）。即使略過驗證也會使用指定的 SNI，
  兩種模式都不會變更全域 TLS 或憑證政策。
- 預設 `expect=ok`。加上 `expect=fail` 會反轉整個探測結果：預期的失敗算成功、
  RTT 為零；意外成功則計為失敗。
- 空白行及整行 `#` 註解會被忽略，`---` 為群組分隔線。
  名稱可重複；限 1..64 個 ASCII 字母、數字、`_`、`-` 或 `.`，
  須以字母或數字開頭，不得以句點結尾，也不得使用 Windows 裝置保留名稱。
- 不支援的選項（包括 relay／source）、重複選項與未知選項一律報錯。

## 探測與計時

ICMP 回報 echo reply 的往返時間；服務探測只回報成功建立 TCP 連線的時間（約每 10 ms 輪詢），
不計入主機名稱解析或應用層檢查。TCP 連線上限為 **2 秒**；整體探測期限包含主機名稱解析，
預設 ICMP **1 秒**、其他協定 **3 秒**。IP 字面值不做名稱解析。

HTTP 只檢查第一個回應的狀態碼，不讀取本文或跟隨重新導向。
HTTPS 若指定路徑，則另讀取本文，直到找到預期文字或讀完回應。

預設同時探測全部目標；`-Sync` 改為逐一探測。`-AsyncMode` 僅為相容而保留，不影響探測模式。
`-Interval` 預設 **1 秒**，代表各輪開始時間的最小間距，不是慢速輪次完成後再額外等待一秒。
不同輪次不會重疊；兩種模式在等待探測時都會處理鍵盤與終端尺寸變化。

部分舊 .NET DNS 操作無法立即取消。逾時或重設後，程式丟棄結果、關閉自己建立的網路資源，
且每個目標最多保留**一個**未完成 task。
尚未收尾時顯示 `Previous probe still finishing`，避免累積背景工作；晚到的錯誤會在重試前處理。

## 畫面與操作

| 按鍵 | 功能 |
|---|---|
| 上／下方向鍵或 `k`／`j` | 捲動目標清單一列 |
| Page Up／Page Down | 捲動一頁 |
| Home／End | 跳到第一頁／最後一頁 |
| R | 取消目前輪次並重設所有目標統計 |
| Q／Ctrl+C | 停止探測、釋放資源並還原終端狀態 |

標題與可見列範圍固定顯示；畫面外的目標仍繼續探測，群組分隔列隨清單捲動。
視窗縮放會限制捲動偏移、清除舊列並裁切窄畫面。
寬度達 80 欄時顯示位址欄：服務顯示 `host:port`，IPv6 服務顯示 `[v6]:port`，
ICMP 只顯示主機；負向目標以 `!` 開頭。
視窗太矮會提示放大，但仍接受按鍵；最後一欄與最後一列保留不繪製，避免終端自動捲動。

`LOSS%` 計算失敗比例；`AVG` 只平均**成功**的 RTT；
`SNT` 為已完成探測次數，包含失敗。
失敗時清除目前 RTT／TTL，改顯示錯誤細節或 HTTP 狀態，不保留過時 RTT。
待完成探測以 `>` 標示，可用 `-BlinkArrow` 讓標記閃爍。

歷史由新到舊排列，每個目標最多保留 **256** 筆：
成功值為 `min(8, floor(RTT / Scale) + 1)`，失敗為 `X`，預期的失敗為 `-`。
使用 `-Scale 10` 時，0 至未滿 10 ms 顯示 `1`、10 至未滿 20 ms 顯示 `2`、70 ms 以上顯示 `8`。

## 參數

| 參數 | 預設值 | 說明 |
|---|---|---|
| `-ConfigFile` | 內嵌目標 | 選用設定檔，也可作為位置參數傳入 |
| `-Scale`、`-s` | 10 | RTT 數字區間寬度，單位毫秒，須為正整數 |
| `-Interval` | 1 | 輪次開始間距，0.01..86400 秒 |
| `-Timeout` | ICMP 1，其他 3 | 覆寫單次探測期限，0.01..86400 秒 |
| `-Sync` | 關閉 | 逐一探測 |
| `-AsyncMode`、`-a` | 無效果 | 相容用參數 |
| `-BlinkArrow`、`-b` | 關閉 | 閃爍待完成探測標記 |
| `-LogDir`、`-l` | 無 | 每個目標附加寫入文字日誌 |
| `-Help`、`-h` | 關閉 | 顯示說明，也接受 `--help` |

每行格式為 `yyyy-MM-dd HH:mm:ss.ffffff RTT AVG SNT`，使用本地時間及毫秒，檔案無副檔名。
同名目標第一列使用 `<name>`，後續列依設定順序加上 `-2`、`-3` 等尾碼，
並跳過任何設定標籤已占用的名稱（不分大小寫）。
因此兩個 HTTPS 範例分別寫入 `blackair-https` 與 `blackair-https-2`，
不會混用記錄；跨次執行附加日誌時，請維持設定順序一致。
寫入失敗會停止監控並報錯，不會默默丟失資料。

## 開發與驗證

Pester 與 PSScriptAnalyzer 只屬於**開發相依**，一般執行不需要安裝：

```powershell
Install-Module Pester -MinimumVersion 5.0 -Scope CurrentUser
Install-Module PSScriptAnalyzer -Scope CurrentUser
Invoke-Pester ./tests/ -Output Detailed -ExcludeTag Network
Invoke-ScriptAnalyzer ./pingpongman.ps1 -Severity Error,Warning -ExcludeRule PSAvoidUsingWriteHost
Invoke-ScriptAnalyzer ./pingpongman.ps1 -Settings @{
    IncludeRules = @('PSUseCompatibleSyntax')
    Rules = @{ PSUseCompatibleSyntax = @{ Enable = $true; TargetVersions = @('5.1') } }
}
```

測試使用可控制的 task 完成狀態與本機 TCP／HTTP／TLS／DNS 服務，不依賴公開網際網路端點。
捲動範圍與按鍵計算不需要真正終端；`Fuzz` 涵蓋產生式解析器與有界狀態案例。
真正 ICMP 測試因權限／防火牆差異標記為 `Network`。

交付前，仍應在實際 Windows 目標機器人工確認：只帶單檔啟動、五種協定及
受信任／不受信任 HTTPS、多於可見列的上下捲動、慢 DNS／探測期間捲動、
縮成窄／矮視窗、忙碌時重設、Q／Ctrl+C 結束，以及原始終端狀態還原。
請記錄實際作業系統、PowerShell／.NET 版本與終端主機，不可由 CI runner 名稱推論覆蓋範圍。

CI 保留 Windows Server 2022／2025 × PowerShell 5.1／7，GitHub Actions 均以 SHA 固定版本。
開發採 `develop` → PR 至受保護的 `main`，須通過四項 Windows CI。
目前個人開發流程不強制審核；合併前仍應確認 GitHub 當下的保護設定，不得繞過。
Release 壓縮檔包含程式、選用設定／文件與 MIT 授權。
使用者只需要程式單檔，其內已包含版權與授權文字。

## 來源與變更歷史

pingpongman 是原名 **deadman-pwsh** 的 PowerShell 移植版本，
**不是**將原始 Python 專案重新命名。

- **原始 Python 專案：**[upa/deadman](https://github.com/upa/deadman)，
  由 ShowNet NOC 團隊為 Interop Tokyo ShowNet 設計。
  原始[提交歷史](https://github.com/upa/deadman/commits/master/)與
  [MIT 授權](https://github.com/upa/deadman/blob/master/LICENSE)保留於上游。
- **PowerShell 移植：**於 2026-03-30 從
  [6c5286d](https://github.com/pichuang/pingpongman/commit/6c5286d) 開始；
  2026-03-31 的 [c8c0498](https://github.com/pichuang/pingpongman/commit/c8c0498)
  將程式整合成單一檔案。
- **四協定改寫：**2026-11-27 的
  [6120b68](https://github.com/pichuang/pingpongman/commit/6120b68)
  加入 HTTP／HTTPS、嚴格設定解析、獨立探測期限、數字 ASCII 歷史與目標清單捲動。
- **更名為 pingpongman：**GitHub 倉庫原地更名，保留 commit ID、issues 與 pull requests。
  執行入口改為 `pingpongman.ps1`，選用設定改為 `pingpongman.conf`，協定行為不變。
  歷史提交與已發布資產保留當時的 `deadman-pwsh`／`deadman.ps1` 名稱，不改寫過去。

本移植版的[完整歷史](https://github.com/pichuang/pingpongman/commits/main/)可在 GitHub 查閱。
上游與既有 PowerShell 移植版的版權聲明均保留於 [LICENSE](LICENSE) 與可散布的單檔程式中。

## 授權與致謝

採 [MIT License](LICENSE)，保留上游來源標示。
原始 Python 設計來自 [upa/deadman](https://github.com/upa/deadman)
與 Interop Tokyo ShowNet NOC 團隊。
私下回報安全問題的方式請見 [SECURITY.md](SECURITY.md)。
