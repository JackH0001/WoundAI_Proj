# WoundAI／WoundAILite iOS 協作指引

> 2027-01-03 依 main `432677324e39aae5fb47ed9eaeda8c740a354ff4`（含 PR #46）的建置設定與程式核對。
> 取代 main 上 2026-06 的舊版；舊版描述的 ImageJ／CoreData 架構不在任何正式 target。
> 本檔描述實作邊界，不是發布紀錄、臨床準確度證明或部署授權。

## 開始前先確認來源

記錄 repo、branch、HEAD、未提交差異及所用 project 設定；先讀使用者當輪限制。
同名資料夾不代表同一 repo／版本：`~/Developer/WoundAI_Proj` 曾停在舊功能分支，
`git branch --show-current` 要實際跑，不能從 `git log` 推斷。
`git remote -v` 可能指向本機暫存副本，推送前必須核對實際目的地。
不要覆寫他人未提交指引、reset、clean 或自動 stash pop。歷史報告、原始影像、深度與稽核都保留。

## App、設定檔與實際建置來源

| App／target | Bundle ID | XcodeGen 設定 | 用途 |
|---|---|---|---|
| WoundAI／`WoundMeasurementApp` | `com.woundai.app` | `project.yml` | 醫療版 |
| WoundAILite／`WoundLite` | `com.woundai.lite` | `project.yml` | 一般建置，不含個人服務 |
| WoundAILite 候選 | `com.woundai.lite` | `project.lite-sandbox.yml` | 個人服務候選、本人流程；固定連 Sandbox 個人服務 |
| WoundAILite 商店版 | `com.woundai.lite` | `project.lite-store.yml`（include sandbox 設定） | App Review、TestFlight、App Store 共用一個組建 |
| 機構版／`WoundAIInstitution` | `com.woundai.app.mmhps20261007` | `project.institution.yml` | 機構服務與權限隔離 |

- 四份設定不可互換。商店版的設定由 `iOS/ci/verify_store_profile.py` 檢查（Release 封存、bundle、
  entitlement、三個內部開關皆為 `NO`、`PersonalService.plist` 與隱私清單來源）。
- 商店版封存有兩道閘門：`ci/check_store_origin.py`（正式服務網址）與 `ci/check_store_privacy.py`
  （商店隱私頁須與 `LiteNativeStore/PrivacyApproval.sha256` 的核准雜湊一致）。兩者目前都未核准，封存會失敗，**這是預期行為**。
  核准雜湊由人員審閱後填入，建置或代理程式不得自行計算後寫入。
- 不直接編輯產生的 `.xcodeproj`。新增或刪除檔案後重跑 `xcodegen generate --spec <對應設定>`。
- YAML 中的組建號不代表使用者安裝的版本，archive 可能覆寫。交付需記錄
  build → commit → spec／覆寫參數 → IPA SHA → 後端允許版本。
- iOS 與 Android 組建號各自遞增；契約對齊不表示版號相同。

醫療版正式來源為 `WoundMeasurementApp/Generated`、`Core`、`Pipeline`、`UI`。
Lite 共用前三者及指定的相機、修邊、影像預覽檔，再加入 `WoundLite/`。
實際資源與 excludes 一律讀 YAML，不把寫死的檔案數當規則。
`Modules/`、`Views/`、`Services/`、`Models/`、`Analysis/`、`Utils/`、`OpenCV/` 是舊 ImageJ／CoreData 架構，
不在任何正式 target 的來源清單；`ImageJCore.swift` 存在不表示產品在呼叫它。
不得為消除文件差異就加入隔離程式。背景見 [`../docs/ios_legacy_quarantine.md`](../docs/ios_legacy_quarantine.md)。

## 商店版的個人服務環境分流

依 `AppTransaction.shared` 已驗證的 App 交易環境與 bundle ID 選擇服務
（`WoundLite/LiteNativeCandidateRoot.swift`，說明見 [`../docs/lite_store_service_routing.md`](../docs/lite_store_service_routing.md)）：

| 已驗證 App 交易 | 個人服務 | App Attest audience |
|---|---|---|
| Sandbox（TestFlight、App Review） | 設定檔固定的 Sandbox 服務 | `woundlite-native-sandbox-v1` |
| Production（App Store） | `LiteNativeStore/PersonalService.plist` 的 `ProductionOrigin` | `woundlite-native-production-v1` |
| 無法驗證、其他環境、bundle 不符 | 不建立服務，保留本機功能 | 無 |

- `ProductionOrigin` 是正式服務的唯一來源；設定值、Sandbox 網址或服務回傳值都不能選它。
  **目前為空字串**，所以商店版無法封存，包括要經 TestFlight 送審的同一組建。
- 審查的內購走 Sandbox；審查時 `AppTransaction` 的環境是否也是 Sandbox，沒有 Apple 明文，不要當作已知。
  若是，審查員會看到 `LitePresentationScope.sandbox` 的外測文案，且 Sandbox 個人服務必須可用。
- 新購前會再驗一次 App 交易環境；IAP 交易的環境必須與服務環境相同，不同環境的舊交易由原環境處理。

## 資料、研究、帳號與訂閱分開

- 醫療版儲存以 `WoundMeasurementApp/Core/WoundStore.swift` 及其契約為準；Lite 以 `WoundLite/LiteStore.swift`
  的 JSON 紀錄及共用加密影像儲存為準。不能概括為 CoreData。
- Lite 本機拍攝、圈選、時間軸、照片對照與 PDF 不等於已研究上傳。既有紀錄不得因登入／訂閱變更而被重建或補猜歸屬。
- 個人雲端辨識會傳送影像；研究路徑另涉及同意、研究批次、RGB-D、標註與回執。不得稱「影像全不離機」，
  也不得把一次辨識成功當作已進研究庫。商店版關閉研究拍攝上傳（`WOUNDLITE_RESEARCH_CAPTURE: NO`）。
- Lite 有 Apple 登入的服務帳號、購買與恢復。不得再稱「無帳號，只有 anon_id」。
- App Attest 在 `WoundLite/LiteAttestClient.swift` 與對應後端驗證。它證明請求來自已登記的安裝，
  **不是**研究同意、訂閱、量測校正或所有雲端服務可用的證明；不可為排錯清除金鑰或另建研究身分。
- 研究撤回／重新加入依 `LiteWithdrawal`、`LiteReconsent` 與服務回執；舊批次仍撤回，新同意不得復活已清資料或自動補傳舊紀錄。
- 刪帳同時發起研究撤回。受理、可見資料清理、歷史版本／備份及金鑰退休的進度分別如實顯示，不把受理成功說成全部銷毀。
- 訂閱、服務額度與研究同意獨立。免費每日 2 次、追蹤 1 處；Plus 每日 10 次、追蹤 5 處。
  方案以伺服器回傳的 `plan` 判斷，次數以 `limit` 顯示；每日額度以伺服器回執為準。
- 隱私文案有兩份：測試版 `../site/privacy/woundlite.html`、商店版 `../site/privacy/store/woundlite.html`（目前為草案）。檔案存在不表示已發布或 Apple 隱私問卷已核對。

## 付款流程的不變條件

修改 `WoundLite/LitePurchaseBridge.swift`、`LiteStoreKitPurchaseProvider.swift`、`LiteNativePurchaseView.swift` 時保持：

- 服務核對有效 15 分鐘；呼叫 StoreKit 付款前的同步回呼內再檢查一次期限、帳號與環境，中間不可加入 `await`。
- 已有交易時導向核對，不發起新購買；已是 Plus 時不顯示訂閱按鈕。
- 期限內已開啟 Apple 付款的交易，到期後仍可確認與恢復。
- 服務入口可用時，恢復購買按鈕永遠可見；未登入時先走 Apple 登入。無法確認 App 來源時只提供重試與 Apple 訂閱管理，不顯示購買。
- 離開方案頁或 App 離開前景，會作廢尚未交給 StoreKit 的購買點擊；不得取消已交給 StoreKit 的交易。
- 跨裝置恢復不得重設當日已用次數。

## 辨識續查與手繪紀錄的不變條件

修改 `LiteHistoryRecognition.swift`、`LiteServiceOperation.swift`、`LiteMeasure.swift`、`LiteStore.swift` 時保持：

- 紀錄頁只能查詢原工作，不送照片、不建立新工作、不覆蓋手繪與面積。
- 顯示結果前須同時核對工作編號、照片雜湊與尺寸、安裝、帳號與服務來源。舊紀錄缺編號時不猜測配對。
- `savedRecognitionAccount` 只用來限制分組與追蹤，不授權任何服務存取。不同帳號的辨識紀錄不得併入同一傷口。
- 離線或無法確認狀態後停止自動查詢，等使用者按查詢。

## 面積與 RGB-D 契約

主要程式入口：`WoundMeasurementApp/Core/DepthAreaEstimator.swift`、`PlanarAreaCalibration.swift`、
`UI/CameraCaptureView.swift`，以及 `WoundLite/LiteMeasurementContext.swift`、`LiteResearchCapture.swift`。

- 貼紙共面校正面積、相機方向投影面積與 LiDAR 表面積分開命名／保存；Lite 不要求貼紙。
- 原影像、原始深度、方向、內參參考尺寸、採集識別碼與遮罩修訂必須相符。禁止猜測配對、填 0 代替缺值，
  或以平滑／補洞後深度冒充原始採集。
- 品質門檻讀目前 estimator 與測試，不沿用舊文件的解析度、FPS、信心分數或平滑半徑作精度保證。
- 深度／體積及多幀融合研究留在獨立 WoundAI3D。演算法測試、可重播、感測器高信心不等於實物精度通過。
- 不同來源／模型輸出契約的歷史面積不得混畫趨勢。
- 醫療版雲端貼紙面積（比例法）已知偏差：MMH 2026-10-18 平面標靶 10 筆平均 +11.5%，來自手持約 10° 傾斜造成的位置偏差；
  同批資料以貼紙定尺度、深度平面修正為 −1.6%，仍是未驗證的研究結果。2027-01-03 決定：面積 v2 可用獨立 PR 納入，條件是先與另一套透視平面算法用同一批標靶比較後只採一套、
  新紀錄標示算法版本、舊紀錄保留原值，並由使用者確認臨床數字會變動。v2 只修正約 2 個百分點，不處理傾斜造成的主要偏差。
  不得自行改公式、乘補償係數或改寫歷史值。
- 邊界未改則保留原面積與版次；有改才建立修訂。重試沿用原操作／回執，不重傳同一原始照片與深度，不重扣額度。

## 研究資料採集方向（2026-12-06 決定，App 端尚未實作）

- WoundAI 醫療版與 WoundAILite 的研究資料，將改用 WoundAI3D 的 ARKit 掃描（`OrbitCapture`）收集；三個產品共用一份有版本號的掃描格式，單張拍攝視為只有一幀的掃描。
- 掃描只用於研究資料：Lite 不顯示 3D 模型或其他 3D 數據（只有面積、深度、深度熱圖）。
- 醫療版的臨床面積**以校正貼紙為準**。醫療版與 WoundAI3D 中的 LiDAR 深度面積解算、3D 建模量測，用於研究迭代及與貼紙面積的交互驗證。
- **通過精確度驗證之前**，LiDAR 深度面積、深度、容積與 3D 量測：
  - 不顯示為臨床數字，不寫入病歷數值、機構匯出或報告的臨床欄位；
  - **可在畫面上列為「輔助參考」**：明確標示「輔助參考，尚未通過精確度驗證」，視覺上與貼紙面積區隔（次要層級、不同樣式），並沿用既有品質閘門——判定不可採用時隱藏數值、只顯示原因；
  - 與貼紙面積差異過大時，以貼紙面積為準並提示不一致（已有「深度與貼紙尺度嚴重不一致」檢查）。
- 驗證通過後，依驗證結果另行決定可升級為臨床數字的項目與適用範圍；在那之前不得自行改變上述顯示層級。
- 醫療版只對 IRB 收案且簽署②訓練同意者啟用；Lite 只對另行同意研究上傳者啟用。上傳前裁切到傷口範圍，檔名與中繼資料不含姓名或病歷號。
- 共用格式凍結、去識別與同意版本就緒前，**不要**在醫療版或 Lite 自行實作多幀採集或新的研究上傳格式。
- Android 醫療版目前未使用 ARCore（相關程式已停用），不在此採集範圍內。

## 驗證與交付

1. 先重播最小相關回歸與既有合成資料；純文件修正不重跑完整實機採樣。
2. 契約差異看 [`../docs/PARITY.md`](../docs/PARITY.md) 與 `../tools/parity_check.py`。看真正的程序離開碼；
   一定要接管線時先 `set -o pipefail`。`cmd | tail; echo $?` 拿到的是 `tail` 的離開碼。
3. iOS CI 以 `../.github/workflows/ios.yml` 為準：醫療、Lite、機構三個 target，加上商店版設定檢查。
4. **PR 的 CI 不跑 StoreKit 測試計畫**。三份計畫分屬不同專案：`WoundLiteCommerce`、`WoundLiteCommerceNative`（sandbox 設定）、
   `WoundLiteCommerceStore`（商店設定），都由 `WoundLiteCommerceLab` scheme 執行，或手動觸發 `lite-commerce-lab.yml`。
   改付款流程時須另跑並回報，不能只引用 CI 的 Lite 測試總數。
5. 用 `../tools/verify_xctest_results.py` 核對 xcresult summary／tree、失敗及精確略過理由。
   不可將測試函式數、通過數、重疊測試集合相加當唯一測試數。
6. 回報分列本機、GitHub CI、模擬器、實機、真實雲端／Apple Sandbox。App Attest mock 或 StoreKit local 不等於真實 Apple 驗收。
7. 翻譯依 `WoundLite/Resources/{zh-Hant,en}.lproj/` 及各 Copy 型別；新增使用者可見字串要經 Copy 型別，不直接寫在 `Text("…")`。
8. 推送、合併、部署、清理、金鑰、TestFlight／外測各自核對本輪授權；既有授權不能自動擴張到下一批。

## SwiftUI 實作注意

- 不在 `body` 內做 I/O 或解碼影像；用 `.task(id:)` 搭配 `Task.detached`。曾因此被系統以記憶體不足終止。
- MB 級編碼（深度 PNG、base64、影像正規化）不放主執行緒，並顯示進度。
- `&&` 右運算元是 `@autoclosure`，不能放 `await`。

## 已知限制（2027-01-02）

- 每日次數仍綁定 2 與 10：`LiteServiceOperation.swift` 的收據驗證與後端五處只接受這兩個值。後端單獨改次數會讓帳本無法讀取，
  已安裝的 App 也會拒收結果。修改前須先完成讀取相容。
- `WoundEditView` 按「完成修邊／完成圈選」時，若所有區域都小於 64 像素，不會有任何反應或提示（Android 相同）。
- 登入後 App 會自動核對同帳號未完成的 Apple 交易；研究撤回、修訂與媒體的續傳則在啟動、回前景與定時觸發，和登入無關。
  只想驗證「登入與查額」時，須先確認沒有這些待處理工作。
- `WoundLite/LiteMeasure.swift` 約 2,140 行，量測、個人辨識、追蹤名額、存檔與草稿在同一檔；修改時避免再擴大。

## 不做未經驗證的承諾

Lite 定位為個人紀錄與看診分享；不新增感染風險、嚴重度或療效自動判定。
用途聲明不能取代產品功能、精度、資料處置與上市規範的實際核對。
沒有可靠尺度／品質時依程式提示限制，不能放寬門檻只為讓測試通過。
不要把舊 README 的設計構想、檔頭註解、未啟用功能或歷史測試數當作現況。
