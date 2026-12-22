# Android ↔ iOS 平台一致性

`tools/parity_check.py` 會讀這份文件。**兩端的差異只有兩種合法狀態：已消除，或在這裡宣告。**
沒宣告的差異一律報錯。

執行：`python tools/parity_check.py`（離開碼 0＝一致）

## 為什麼要有這份文件

漂移不會有徵兆。這個專案實際發生過四次：

| # | 發生了什麼 | 症狀 |
|---|---|---|
| 1 | iOS 的預設後端網址抄自已廢棄的 service | 「登入失敗」，而訊息叫人去查帳密 |
| 2 | `Pipeline/` 8 個檔沒被加進 Xcode 專案 | 躺三個月，git diff 看起來一切正常 |
| 3 | Android 加了 `wound_polygons`，iOS 沒接 | 第二個傷口沒有初始輪廓 → 在訓練集裡被標成背景 |
| 4 | Android `versionCode` 前進，iOS 沒跟 | 「你裝的是哪一版」答不出來 |

第 3 類最危險：**沒有錯誤、沒有警告，只有訓練資料悄悄變錯**。

## 已宣告的差異

改動這一節時，請一併寫下**為什麼**與**打算什麼時候消除**。
**過期的宣告比沒有宣告更危險**——它會讓一個真正的新落差被當成「早就允許了」而放行。
所以補完一項就要從這裡刪掉，不要留著當歷史紀錄（歷史請看 git log）。

```yaml
# 格式：<檢查項>: <識別子>  # 理由
allow:
  annotation_field_missing_android: [depth_map_png, depth_conf_png, depth_format, depth_scale, camera_intrinsics]
  endpoint_missing_android: [/api/v1/depth, /api/v1/lite/segment, /api/v1/lite/annotation, /api/v1/lite/annotation/revision]
```

### 醫療版發布版號差異（2026-10-05，方案 B）

<!-- release-version-exception -->
```json
{
  "android": 31,
  "ios_medical": 27,
  "reason": "MMH iOS 39 與 Android 31 對齊容量等待、不可繞過的伺服器重試期限、待傳續傳及撤回收據核對；Android 尚無 LiDAR 採集。iOS 27 延續隔離示範服務、登入 UX、量測圖片縮放及修邊工具，新增臨床拍攝導引與多指／ROI 修復；Android 30 新增既有行政副本直接重試兩張影像輸出（不上傳）並補上組織修訂統計送件防呆；Android 29 修正範例待傳與登入核對競態；延續 Android 28 補上的 Play 27 實測回報的快速量測 UI、待傳重複確認鎖定、保存競態與修邊座標／ROI 復原；延續 16 KB、RBAC 與機構內測疊圖匯出，增加保存收據核對、送件等待／防重複點擊及登入 UX，但尚未交付全部 iOS UI 功能，不以單純升號宣稱功能一致。",
  "alignment_trigger": "下一次 Android 正式 release 交付對應示範連線與登入 UX 並通過 Windows 驗證時，核對當時兩端 build，移除或重新明確登記此差異。任何一端先升號均使本登記失效。"
}
```

本次版號例外僅限 **Android 31 與醫療 iOS 27**，依據為 `Android/version.properties` 與 `iOS/project.yml`。機構版的 `iOS/project.institution.yml` 另設 39，WoundLite 也單獨編號。此處核對原始碼設定，實際分發版本須另查。缺少理由或對齊條件、任一版號變更、重複登記或同號後仍保留例外，均應拒絕。

`/api/v1/lite/annotation/revision` 是 Lite 28 的修訂回執端點，仍屬 iOS Lite 產品邊界；Android Lite 若日後建立，必須撤銷相應宣告並實作同一契約。

### iOS-only 端點（2026-08-21 宣告）

三個 iOS 有、Android 無的端點。**兩者的「無」是不同性質的**，分開說：

| 端點 | Android 為何沒有 | 消除計畫 |
|---|---|---|
| `/api/v1/depth` | 原始 LiDAR 深度補傳；Android 機型無 LiDAR | 隨上方深度欄位的 ARCore 決策一起定 |
| `/api/v1/lite/segment` | WoundLite 是 **iOS 專屬產品**，Android 沒有民眾版 | **不打算消除**——這是產品邊界，不是實作落後 |
| `/api/v1/lite/annotation` | 同上 | 同上 |

⚠ 後兩者屬「永久宣告」。過期的宣告比沒有宣告危險，但**產品邊界造成的差異
若不宣告，每次跑 parity 都會紅**，紅燈久了就沒人看——那才是真正的風險。
若日後推出 Android 民眾版，這兩行要立刻刪掉。

補充（來自 `codex/windows-preclinical-readiness-20260821` 的宣告，合併時刻意保留）：

- `/api/v1/depth`：在 ARCore 決策定案之前，**不可只為了讓 parity 變綠而加一個沒有資料來源的空呼叫**。
- `/api/v1/lite/*`：若日後建立 Android Lite variant，要做的不只是刪掉這兩行宣告，還必須接上
  完整的身分、同意與資料隔離流程——**不可把 Lite 權限混入醫療端 App**。

### WoundAILite 個人方案及用量（2026-12-22）

只有 iOS Lite 使用個人服務。簽署的 `POST /api/v1/lite/service/balance` 請求仍只接受 `anon_id` 和 `account_sha256`，不會接受客戶端指定方案。回應沿用 `v=1`，新增 `plan`（`free` 或 `plus`）及 `plus_limit`（升級後全日總額）。既有 iOS 解碼器會忽略額外欄位。沒有交易綁定的免費帳號，以及已驗證的 Apple 訂閱狀態，都由伺服器決定方案。查證失敗時保留未知狀態，避免顯示可購買或可增加次數。

- 新版 App 以明示方案判斷是否已訂閱，顯示次數時讀取正整數 `limit`。若僅有方案而缺少 `plus_limit`，可顯示方案，但不承諾升級能增加今日次數。缺少兩個新增欄位的舊版 v1 只相容已知的 2 與 10。無效、空白或未知方案不會降回免費。
- 今日免費總額 2、Plus 總額 10、嘗試上限 30 維持原值，升級及恢復均沿用當日用量。預留尚未結束、嘗試已用盡、或升級無法增加次數時，量測頁不提示為增加額度而升級。追蹤名額依已核准的方案決定，分別為 1 與 5。
- 本次不改簽署的額度政策、舊收據、帳本及遷移稽核格式。日後調整次數仍需同步檢查舊客戶端相容性、辨識收據允許值、帳本與政策版本、方案文案及商店揭露。僅更新伺服器數字無法保證舊 App 繼續運作。

### annotation 深度欄位（iOS 有、Android 無，2026-08-18 宣告）

iOS 隨標註上傳 LiDAR 深度圖（`depth_map_png` png16_mm）＋置信度＋內參＋尺度，
供 WoundAI3D 精度研究與訓練（wire format：`docs/depth_capture_contract.md`；
②訓練同意閘門；後端 `/api/v1/annotation` 已驗證與儲存）。

Android 硬體無 LiDAR，可走 ARCore Depth（`depth_source: arcore_depth`），但精度與
LiDAR 差一級。**消除計畫**：iOS phantom 誤差表已完成（2026-08-18：正拍投影 ±5%、
斜拍校正 ÷cosθ ±3%），供 Windows 端評估 ARCore 路線是否值得做；決策後
要嘛 Android 補上（宣告刪除），要嘛在此改註「Android 不做，永久宣告」。

### ⚠ 更正（2026-08-19）：`quality` 的方向先前寫反了

原本宣告「`quality`：iOS 有、Android 無」。**實際是 iOS 讀了但從來沒送出。**

證據：主控台送件清單裡每一筆的品質欄都是 `—`，含 2026-08-09 那四筆 iOS 紀錄。
讀碼確認 `BackendClient.swift:617` 有 `obj["quality"] = v`，但兩個呼叫端
（`MeasureFlowView.swift:500`、`ReviewView.swift:271`）都沒有傳。

`parity_check` 報不出來——它檢查「送出程式碼裡有沒有出現這個欄位名」，
而那行確實在。缺的是呼叫端。**這是「宣告在、值不在」的第三次**
（前兩次：`resume = null`、`initialPolygons = emptyList()`）。

已交辦 iOS 端補呼叫端，見 `docs/handoff_2026-08-19_windows_to_mac.md` 第 1 項。

### 已消除：`quality`（Android，2026-08-10）

iOS 讀取 classify 的 `quality`（對焦、過曝、marker 大小與傾斜）並隨標註送回後端，
Android 先前不讀。後果是後端 `/api/v1/dataset/manifest` 的品質門檻
（`min_focus` / `max_clipped` / `max_skew` / `min_marker_frac`）**只篩得掉 iOS 收的樣本**——
門檻對缺欄位的紀錄一律放行（舊紀錄本來就沒有，擋掉會把早期樣本整批丟掉），
於是 Android 收的模糊、過曝、角度過斜樣本會照樣進訓練集，而報表上看不出來。

Android 已於 `ClassifyResult.quality` 讀取、`submitAnnotation(quality=)` 回送。
端上**不挑鍵、整包收**：後端加了新指標而端上硬編一份清單去挑，那個指標就永遠不會落盤，
且沒有任何地方會報錯。

### 已消除：`/api/health` 降級警示（2026-08-10）

Android 已在 `BackendClient.health()`、`BackendWarmup.degradedBanner()` 補上，
顯示於個案管理頁常駐橫幅與連線測試結果。

⚠ 健康度**在登入之前問**（`/api/health` 免認證）。放在登入成功之後的話，
帳密還沒設對時就永遠看不到降級——而這兩件事的處置完全不同：
一個叫人改帳密，一個叫人找管理者。

### 兩端共有的限制：補送路徑不帶 `quality`

`quality` 只在**當次量測**送得出去。從時間軸補送標註時，那些指標已經不在手上——
兩端的 measurement 紀錄都只存 `quality: String`（值是 `"backend"`，是資料來源標記，
不是品質指標），沒有欄位放這幾個數字。

後果：補送的那一筆在訓練集匯出時**篩不掉**。這是兩端一致的行為，所以不是 parity 落差，
但仍是缺陷。要消除得加一個 DB 欄位（`qualityJson`）與 migration，兩端同步做。

## 不在自動檢查範圍內的（需人工確認）

契約一致 ≠ 功能等價。以下要靠實機測試與這張表。

⚠ **這張表自 2026-08-18 起有 49 天沒有更新**，期間兩端各自又改了十幾輪 UI。
2026-10-06 的盤點一次補進九列新差異，並更正兩列已經過期的狀態——而這兩列的
更正是查程式碼查出來的，不是有人記得。這正是本文件開頭那句「過期的宣告比沒有
宣告危險」的實例：表上寫 ❌ 的東西其實早就做完了，於是沒有人再去看它，
真正的新差異也就一起躺在表外。

**維護規則**：任一端動到使用者看得到的行為（畫面、手勢、提示、顏色、等待時間），
就在這一輪把對應的列改掉或新增一列。不確定另一端有沒有，就去 grep——
查證的成本遠低於一列過期宣告的成本。

| 功能 | Android | iOS | 備註 |
|---|---|---|---|
| 個案結案 | ✅ | ✅ | iOS：個案清單長按 →「結案」（2026-08-21 核對，此列先前過時） |
| 個案刪除（限空個案） | ✅ | ✅ | **2026-10-06 更正**：iOS 早已實作（`CaseAndConsentViews.swift` 個案列長按 →「刪除（僅限沒有任何量測的個案）」），此列先前過時 |
| 時間軸單筆刪除 | ✅ | ✅ | **2026-10-06 更正**：Android `65fa275`（標題即「補齊與 iOS 的最後一個缺口」）、iOS `CaseAndConsentViews.swift`「刪除這筆量測（含加密影像與深度）」；此列先前過時 |
| ArUco 貼紙誤認排除 | ✅ | ✅ | iOS：≥70% 落在貼紙外擴 15% 框內的輪廓自動剔除＋提示 |
| 多處傷口：讀 `wound_polygons` | ✅ | ✅ | |
| 多處傷口：修邊畫面初始輪廓 | ✅ | ✅ | iOS 走 `RasterOps.buildRaster(polygons:)` |
| 多處傷口：送 `gt_polygons` | ✅ | ✅ | iOS 走 `RasterOps.rasterToPolygons` |
| 修邊：組織按鈕呈現實際疊色 | ✅ | ✅ | iOS 實色 chips（2026-08 實機修正） |
| 修邊：工具切換不讓影像跳動 | ✅ | ✅ | iOS tissueRow 恆定高度 |
| 修邊：擴張不造成過標 | ✅ | ✅ | iOS `expandIfNeeded`＋段落過長不補間；實機多輪驗證 |
| App 內使用說明書 | ✅ | ✅ | 共用 `manual.html` 單一來源 |
| 我的送件清單 | ✅ | ❌ | iOS 為單筆複核（ReviewView），清單視圖待補 |
| 時間軸趨勢圖 | ✅ | ✅ | iOS `TimelineCharts` 面積/PUSH 雙圖＋±% |
| 免貼紙深度量測（LiDAR） | ❌ | ✅ | iOS 專屬硬體；對照卡＋品質閘；Android 見上方 ARCore 宣告 |
| 端上分割 / 端上 ArUco | ❌ | ❌ | 兩端一律走後端；iOS 民眾版留有地端模型槽（`WoundLite/Models`） |

**以下十二列為 2026-10-06 盤點新增**（2026-10-07 整合核對：Android `03bc72d`、iOS 本機保全 `a162b1c`；未宣稱跨平台實機驗收完成）

| 功能 | Android | iOS | 備註 |
|---|---|---|---|
| 拍攝：對焦狀態引導 | ❌ | ✅ | iOS `25cbff7`：中央 AF 框（黃＝對焦中／綠＝完成）＋ POI 置中連續對焦；訊號源刻意雙重（`isAdjustingFocus` 在 LiDAR 相機不觸發 → 併用 `lensPosition` 變動＋0.45s 靜止）。Android `CameraCaptureScreen.kt` 沒有相同的 AF 狀態引導；CameraX 預設自動對焦是否成功仍需實機驗證，不能从未寫顯式 AF 控制推論「完全沒有對焦」。<br>⚠ 嚴重度最高：近距特寫沒鎖焦就是糊的，而糊照的 ArUco 角點誤差會**直接變成面積誤差**，後端照回 200。<br>移植路徑：CameraX 無公開的 AF 狀態觀察點，需 `Camera2Interop.Extender.setSessionCaptureCallback` 讀 `CaptureResult.CONTROL_AF_STATE` |
| 拍攝：取景提示含「約佔畫面 1/6」與後果 | ❌ | ✅ | Android 只寫「與傷口同框、盡量平貼」。1/6 規則在 Android 其實存在——但寫在 ArUco **失敗之後**的錯誤訊息裡，而提示要在拍之前才有用 |
| 拍攝：提示文字有半透明底 | ❌ | ✅ | Android 是裸 `Text` 疊在即時預覽上，亮膚色／反光構圖下讀不到；iOS 用 `black.opacity(0.45)` 圓角底 |
| 拍攝：圓形快門鍵 | ❌ | ✅ | iOS 72pt 圓形（相機的標準操作語彙）；Android 是文字按鈕「拍攝」。純外觀，列入備查 |
| 修邊：組織按鈕色塊實心可辨 | ❌ | ✅ | `fda4c8a`（Android）先做，iOS 抄過去後**實機回報「α115 再乘 0.4 淡到像空心按鈕」**，改為不透明底色（選中 0.95／可用 0.65／停用 0.35）。Android 仍是 `Color(T_COLORS[c])` 半透明 α≈0.45、停用 α≈0.18——正是 iOS 回報的那個值。<br>這一列是**反向 backport**：差異的來源是 iOS 多做了一輪實機修正 |
| 修邊：底稿 `seedAuto` 不卡主執行緒 | ❌ | ✅ | iOS `25cbff7` 註明**實測 >10 秒白凍**，改背景 `runSeed` ＋鎖畫布提示。Android `WoundEditScreen.kt` 的 `seedAuto` 仍在 `remember { }`（＝組合／主執行緒）。<br>諷刺的是 Android 自己在 `stamp()` 裡已寫明 seedAuto「在 2200² 上是近千萬次寫入，跑在筆畫進行中的主執行緒上」並為此限定只在 B_PAINT 呼叫——**但開畫面那一次仍是同步的** |
| 結果頁：組織圖層 | ✅ | ✅ | Android `AnalysisPreview.kt` 提供輪廓、組織及校正框。iOS `TissuePreview.swift` 可切換組織遮罩，並標示自動預覽或已儲存修邊。 |
| 結果頁：組織層取自醫師修邊柵格 | ✅ | ✅ | Android `rasterTissueOverlay` 和 iOS `TissuePreviewRenderer.render` 優先使用已存柵格。自動預覽需另外區分，不能視為醫師確認。 |
| 結果頁：雙指縮放平移檢視細節 | ✅ | ✅ | Android `AnalysisPreview` 支援縮放、平移與重設。iOS `WoundZoomPreview` 使用 UIScrollView。兩端手勢仍需分別實機驗收。 |
| 紀錄檢視（時間軸）：疊加已存輪廓 | ✅ | ✅ | Android `MeasurementReviewScreen` 與 iOS `ReviewView` 都有已存輪廓與修邊柵格的顯示路徑。需核對照片座標與尺寸，避免錯位。 |
| 結果頁：圖層開關的狀態編碼 | ❌ | ✅ | iOS 實心＝顯示／空心＝隱藏，底色對應圖上框色，再加眼睛圖示（雙重編碼，強光下仍可辨）。Android 為 Material `FilterChip`，只有深淺差 |
| 校正框顏色 | 綠 `0xFF39FF6A` | 綠 | Android `AnalysisPreview.kt` 與 iOS `MeasureFlowView.swift` 都提示使用者確認綠框是否框住校正貼紙。 |
| 匯出量測結果疊圖 | internalTest 可寫共用相簿；MMH 配置關閉 | MMH 可選加密私密副本／手動匯出 | Android MMH `mmhValidation`／`mmhInternal` 未對齊 iOS 私密副本開關；不得以一般 internalTest 的共用相簿功能冒充 MMH 安全輸出。 |


## 加新功能時的流程

1. 一端做完後，**先跑 `parity_check.py`**——契約層面的漏接會當場被抓到
2. 另一端跟上；跟不上的話，在上面的表裡寫一列，註明原因與預計時程
3. 核對兩端發布版號；有意不同步時，在上方登記精確版號、原因與對齊條件，不能默默跳過檢查。

## MMHPS20261007 機構特殊內測（2026-10-11 更新）

只比較醫療端 WoundAI Android/iOS；WoundLite 不納入機構版。一般 Android internalTest 仍指向舊服務，不可當成 MMH 版。新增 mmhValidation 與 mmhInternal 固定 MMH 私有 candidate，Google 門禁與 WoundAI 角色分別驗證。iOS MMH 1.0(33) 已啟用 TestFlight 內測；外測未提交，Android Play 內測未啟用。Android 此路徑未實作完整深度採集，不能宣稱與 iOS RGB-D 等價。iOS 私密副本預設關閉、需手動匯出；Android 對應功能仍待實作。各項實測範圍見 `android_revision_ack_validation_20261011.md`、`ios_mmh_login_upload_validation_20261011.md` 與 `mmh_store_release_checkpoint_20261011.md`。

## 2026-10-17 醫療結構化資料基礎（尚未啟用表單）

`engineering/contracts/medical_wound_catalog.json` 為唯一代碼表，產生 Swift／Kotlin／Python 三份離線字典。三端以同一份 83 組有效／無效案例測試合法組合。新增選單元件尚未取代正式個案建立頁；SQLite／Room 遷移、量測與 outbox 快照、能力協商及完整實機工作流列為後續接線閘門。

`wound_profile` 是可選的新 annotation 契約，只允許代碼，不含病例號或特殊備註。兩端傳輸介面在使用新欄位時要求後台回傳相同 profile；缺少或不符均不得宣稱保存成功。後台將 profile 放入修訂身分與匯出清單，舊請求無 profile 時不更動其修訂算法。未啟用新量表總分。
