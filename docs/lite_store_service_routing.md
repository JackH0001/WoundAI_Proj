# WoundAILite 個人服務與 StoreKit 環境

一般商店版本使用 `iOS/project.lite-store.yml` 產生 Xcode 專案。此設定保留 App 內的個人服務與本機紀錄，依 `AppTransaction.shared` 已驗證的 App 交易及 bundle ID 選擇個人服務。既有 `project.lite-sandbox.yml` 繼續用於原候選及指定本人流程。

| 已驗證的 App 交易 | 個人服務 | App Attest 請求 audience |
| --- | --- | --- |
| Sandbox | 專案已固定的個人 Sandbox 服務 | `woundlite-native-sandbox-v1` |
| Production | App 內 `PersonalService.plist` 的 `ProductionOrigin` | `woundlite-native-production-v1` |
| 無法驗證、其他環境或 bundle 不符 | 保留本機功能，購買不會啟動 | 無 |

`iOS/LiteNativeStore/PersonalService.plist` 的正式服務欄位目前為空。啟用正式服務前，需將已獨立驗收的 HTTPS 來源寫入此檔並重建 App，驗證該服務核對自己的 audience 及 Production 購買。App Attest 在 Apple 分發組建採用 production 簽章環境，服務使用的 audience 另外表達用途。[Apple 的 App Attest 分發文件](https://developer.apple.com/documentation/devicecheck/preparing-to-use-the-app-attest-service)

新購需再次確認 App 交易環境、商品報價、原服務帳號及期限，成功後另核對 IAP 的已簽環境。恢復、未完成購買與即時更新只處理所在環境的交易。已驗證的另一個 Sandbox／Production 環境的舊交易由原環境保留。未驗證資料、同環境帳號不符，以及新購實際回傳的環境不符，都依既有核對流程停下。[Apple 的 App 交易環境](https://developer.apple.com/documentation/storekit/apptransaction/environment) · [Apple 的 IAP 交易環境](https://developer.apple.com/documentation/storekit/transaction/environment)

| 由 TestFlight 覆蓋更新到商店版 | 使用者可看到什麼 |
| --- | --- |
| 已存入傷口時間軸的照片和觀測紀錄 | 同安裝繼續從既有的本機紀錄索引及媒體目錄讀取。 |
| 還在原個人服務的拍攝草稿、待查詢作業及購買確認紀錄 | 保留在原環境，以同一環境的原帳號和作業續接。切換到另一環境的待處理清單不顯示這些項目。 |
| 研究資料 | 維持研究服務獨立同意。正式版啟用前另驗收正式帳號的研究撤回與刪帳關聯。 |

TestFlight 和 App Review 的 IAP 使用 Sandbox。Apple 定義 App 下載交易與 IAP 交易的環境各自代表該交易的簽署環境。仍須用 Apple 分發的實物驗證首次登入、新購、舊訂閱恢復，以及審查員進入同一組建時可使用的服務。在只有正式服務或只有候選服務可用時，不以另一服務代為確認交易。[TestFlight 訂閱測試](https://developer.apple.com/help/app-store-connect/test-a-beta-version/testing-subscriptions-and-in-app-purchases-in-testflight/) · [App Review 的購買環境](https://developer.apple.com/help/app-review/before-submitting-for-review/configure-in-app-purchases)

## 封存檢查

商店專案在 Xcode Archive 前執行 `iOS/ci/check_store_origin.py`，使用已追蹤的 `LiteNativeStore/PersonalService.plist`。正式網址留白、與已知 Sandbox 或研究網址共用、含帳密、連接埠、路徑、查詢或非 HTTPS 時中止。這項檢查也套用於想透過同一份商店封存交付的 TestFlight。獨立的測試專案及模擬器的一般 build 和 test 繼續可用。

在 iOS 目錄執行 `python3 -B ci/verify_store_profile.py` 可核對產生的建置階段、模擬封存正反例與 URL 驗證。檢查不連線，無法證明服務存在或已接受正式交易。設定正式網址前仍需確認獨立部署、服務版本、簽署、審查與正式隱私頁。保留空值直到完成實際驗收。
