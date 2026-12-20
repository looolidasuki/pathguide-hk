# 領路通 PathGuide 後端與資料契約

2026-12-15 規格整理；遠端基準 `3b5a0246`。服務部署、帳本及最新本機開發分別核實。[前端](FRONTEND-DESIGN.zh-HK.md) · [模型](DATASET-REVIEW.zh-HK.md)。

<a id="service-scope"></a>
<a id="service-state"></a>
<a id="1-已有程式與缺口"></a>

## 1. 服務現況

| 能力 | 工作區與最後有紀錄的狀態 |
|---|---|
| 帳號與私人聯絡 | 已接 Firebase Google 登入、本人 profile、選填聯絡人及帳號刪除流程。其他登入方式待接。 |
| 照片提交與覆核 | 客戶端與提交／清理 Functions 已有程式。七個問題／覆核 callable 及工作台已有本機合成驗證。照片上傳及覆核預設關閉，最後部署紀錄未涵蓋兩組服務。 |
| 場景描述 | 11月27日歷史部署及許可證據；該窗口12月2日到期，現行部署／許可需只讀核實，不自動續期。[證據](../verification/scene-access-renewal-20261127.json) |
| 室內錄路 | 同層商場路網已接 iPhone 開發分支及本倉庫 Android 移植線，資料留在手機。場地及讀屏驗收待做。雲端同步與私人模型未接。舊版固定路線的路標類型及方向已有 `1.11.0+29` 裝機證據。 |
| Android 步行代理 | `computeWalkingRoute` 有程式，部署與真機待核。iPhone 戶外路線由 MapKit 處理。 |
| 訓練與模型交付 | iPhone 開發分支及本倉庫 Android 線接通本機路標候選儲存及人工覆核。雲端快照、排程、GPU worker、registry 及私人更新未接。 |

工作區現依 Firebase Functions v2 Multi-Codebase 拆為 `nav-proxy`、`scene-vlm`、`user-data` 三個獨立部署單元（合共 12 個 export，含照片合規、場景描述、步行代理及預設關閉的回饋收件）。共用 AI／analyzeMenu 的雲端版本見下文，不等同遠端開發分支的原始碼或使用者已安裝版本。 [後端配置](../backend/firebase.json) · [使用者資料入口](../backend/services/user-data/index.js) · [照片開發紀錄](../verification/baselines/2026-10-23.phase4-verification.json) · [場景部署及許可](../verification/scene-100-five-days-20261109.json) · [手機交付收據](../verification/release-receipts/app-1.11.0+29.json)

<a id="data-contracts"></a>

## 2. 帳號、照片與人工覆核

帳號 UID 來自核實的 Firebase token。照片及場景 callable 另核 App Check、`expectedUid`、有效帳號及刪除 guard。本人 profile 與聯絡資料各有存取規則。訪客可用本機辨識及本機錄路。雲端描述、照片回報、訓練及路線同步各自按用途授權。 [Firestore 規則](../backend/firestore.rules) · [Storage 規則](../backend/storage.rules)

**AI 智能閱讀及共用 AI 契約：** v4／v5 只於使用者主動提交時傳一張 JPEG、用途及本次問題（全文朗讀無問題）；不傳 OCR、原始錄音或對話歷史。新版箭嘴的介面規格與現行確認差異見[前端](FRONTEND-DESIGN.zh-HK.md#current-state)。照片回報、訓練等其他用途的授權獨立處理；服務端管理憑證、權限、限額及請求身份。AI 智能閱讀的離線後備只讀本機 OCR，不提供離線 AI 自由問答或查價；仍在使用的既有餐牌模式及必要本機解析須保留，原有能力以本機程式與驗收核實，不受 AI 雲端契約取代。AI 可輔助文字理解，不得代替 App 確認實際樓層或決定轉向。

**雲端及本機快照（2026-12-15 約 11:00 香港時間）**：Firebase 私人試驗 `analyzemenu-00004-lis` 的 v4 問答為 512 輸出 tokens；v5 完整朗讀為 4096 輸出 tokens。v4 問答放寬至 4096 的候選仍未部署。部署記錄不代表安裝或真機通過。取消完整朗讀確認是 App 規格改動，並非雲端版本或權限變更。 這是歷史時點證據而非固定規格；以當前本機 contract、已部署 revision／設定及對應測試核定有效輸出限制，不自動部署或放寬配額。

不得自動加入訓練。重拍、換相、離頁或取消作廢舊結果及朗讀；驗身份、App Check、權限、逾時、用量、拒答、完整結構、引用、遲回覆、帳號切換、私隱及保留。供應商保留政策須另核，不為格式問題取消安全 guard。

<a id="2-現行照片流程與資料"></a>

### 照片提交與保留

`getPhotoConsent`／`setPhotoConsent` 管理 `users/{uid}/private/photoConsent` 的通知版本與同意 epoch。客戶端取同幀 JPEG 與預測，按專案／UID／epoch 放入加密待傳佇列，有 Wi-Fi 時由 `submitPhoto` 傳送。伺服器驗相片格式、尺寸及配額，解碼重編碼移除 EXIF／GPS／XMP，分別記來源及清理後 SHA，再以 object generation 綁定私人 JPEG。相同 UID、photoId、來源 SHA 及 epoch 的重試沿用既有結果及配額，物件禁止覆寫。

| 項目 | 資料及界線 |
|---|---|
| 本機 | 待傳最多 50 張／50 MB，七日到期。離線撤回立即停止本機擷取及待傳，恢復連線後補交撤回。 |
| 雲端 | 記錄在 `users/{uid}/photos/{photoId}`，照片在 `unconfirmed_photos/{uid}/{photoId}.jpg`。每張 JPEG 上限 2 MiB，從 callable 提交。本人透過 `listPhotoProgress` 讀進度。 |
| 配額 | `photoQuotas/{UTC日期}` 每日總候選 100 張、自動 50 張、場景取樣 10 張。自動候選及場景取樣至少相隔 30／60 秒。觸發為 `manual_report`、`low_confidence`、`scene_sample`。 |
| 清理 | 未覆核照片及關聯問題預設三十日，核准問題沿用原到期日。`expirePhotoCandidates` 每小時每批最多 200 張，`removeLatePhotoObjects` 處理遲到物件。 |

[照片政策](../backend/services/user-data/photo_policy.js) · [共用認證守衛](../backend/services/user-data/auth_guard.js) · [裝置待傳佇列](../app/lib/photos/encrypted_photo_queue.dart)

<a id="3-管理員覆核與自動批次覆核api本機驗證部署排程未啟用"></a>

### 管理員覆核

| Callable | 契約 |
|---|---|
| `submitPhotoIssue`、`getPhotoIssue` | 本人提交／查看 `misclassified` 或 `missed`，綁已驗證且未到期照片。每照片一件，以 UID＋reportId 冪等，空預測可作漏認。距離及文字回報仍待另訂契約。 |
| `getPhotoReviewItem` | 覆核者讀取回報、原預測及標註。明確要求時才傳指定 generation、SHA 相符的 JPEG，回傳前再驗權限、同意及 revision。 |
| `submitPhotoReview` | 接件、存稿、退回、爭議、拒絕或由另一名 adjudicator 核准。`expectedRevision` 防覆寫，交易同步寫狀態、修訂、requestId 收據及照片指標。 |
| `withdrawPhotoIssue` | 本人撤回並作廢核准指標。重試回目前狀態及原已套用版本。 |
| `listPhotoReviewQueue`、`listPhotoReviewHistory` | 待辦由最舊開始，歷史由最新修訂開始，逐頁重驗用途、權限及期限。待辦游標只有時間、隨機 queueKey 及狀態。 |

覆核權限同時核對 token、當前 Auth 的 `photoReviewer` claim 及啟用中的伺服器人員記錄。服務拒絕覆核者處理本人的回報。核准要求十類全圖 coverage、框及映射有效、定義與來源群組齊備，以及人工核實聲明。預測、回報主張、人工答案及修訂各自保存。`humanReviewed` 須配合抽覆。現有核准範圍為 `personal_development_only`，共用訓練另取同意。

本機工作台可用 `pnpm workbench:build`、`pnpm workbench:demo` 走合成接件、修框及雙人核准，使用 localhost Emulator、測試角色及合成 JPEG。正式模式 `pnpm workbench:serve` 從瀏覽器以 Google 登入及 App Check 直接呼叫區域 callable。本機設定在忽略追蹤的 `backend/workbench/config.local.json`。草稿與登入狀態留在記憶體，換帳號、登出或離頁清理相片與舊回覆。開通需部署覆核 Functions 與索引，指定人員、抽覆規則及待辦上限，驗真實 App Check、撤權及清理，再配置 `PHOTO_REVIEW_ENABLED`。工作台合成流程證據保留在工作區 `verification/backend-photo-review.json`。

<a id="5-撤回刪除與失效"></a>

### 裝置回饋草稿

「記錄回饋」是獨立用途。前景工作階段只在記憶體保留最近 45 秒、最多 120 項的導航或辨識事件。按掣前的片段用獨立裝置金鑰（`pathguide.feedback.aes.v1`，iOS Keychain／Android Keystore）與 AES-GCM 原子保存：iOS 套用 Complete 檔案保護及備份排除；Android 存於 App 私有目錄 `feedback_v1`（`allowBackup=false`，資料擷取規則排除雲端備份）。草稿可選填本機錄音或主動選相（`MenuPlugin.pickFeedbackPhoto` 縮至長邊 768、JPEG 65%、上限 256 KiB）；沒有連續收音、存相或背景傳送。現有相片問題服務要求已上傳相片及另行同意；工作區現已於 `user-data` 服務實作獨立的 `submitFeedback`／`listFeedbackStatus`／`expireFeedbackItems`（由 `FEEDBACK_INTAKE_ENABLED` 控制，預設關閉，前端 `FeedbackPage` 亦未接線），支援以 32 碼回饋 ID 冪等重試、JPEG 剝 EXIF 與 WAV 標頭校驗、每日 24 筆上限及 30 天過期清理，並隨帳號刪除一併清除 `feedback_attachments/{uid}/`。收件介面以同一回饋 ID 重試，確認送出並取得成功結果後才更改本機狀態。[回饋收件實作](../backend/services/user-data/feedback_intake.js) · [工程驗證](../verification/outdoor-replay-feedback-20261127.json) · [後端架構證據](../verification/backend-architecture-20261204.json)

### 撤回、刪除與失效

撤回令舊 epoch 失效，阻止新提交及覆核存取。`deletePhotoAccountData` 先核近期登入並建刪除 guard，再清理該 UID 的資料及物件。App 在清理後移除 Auth 身分。未啟用照片且沒有照片同意記錄的帳號，沿用原有本人資料刪除路徑。逾期刪除按 generation 清理，遲到事件不可重建記錄。實體副本需待清理流程，離線副本要重連才可得知撤回。加入 worker、快照或 registry 後，先封新工作及下載、取消或隔離在途工作，再逐項清理私人產物。 [帳號刪除客戶端](../app/lib/account/firebase_accounts.dart) · [刪除服務](../backend/services/user-data/photo_functions.js)

<a id="scene-contract"></a>

## 3. 雲端場景描述

以下為遠端基準場景專用契約及歷史部署證據，勿強制套用至共用 AI 所有任務。11月27日紀錄為 asia-east2、Node22、qwen3-vl-plus；實際服務、開關及有效許可先只讀核實。

- **輸入與回覆。** 指定帳戶通過身分、App Check 及刪除 guard 後，只傳當前 JPEG（最多 512 KiB、長寬各不超過 1280）。後端剝 EXIF 並縮至最長邊 512px，模型、prompt、端點及金鑰由伺服器控制。v1 回兩至三句。v2 的 `overview` 回兩至三句，`update` 回一句，附有界 `observations`。完整核驗文字、分類、位置及細節才回有效內容。v2 prompt 要求最多三項重點，validator 上限六項。只接受指定分類和左／中／右位置。拒絕時以固定診斷分類記錄原因，無原文或補發修復請求。
- **用量與停止。** 先在交易內預留再呼叫供應商。v1 冷卻 45 秒，v2 三秒。同帳戶一個在途，重複 ID、到期或預留不足會停止。每次保守預留 2458 microUSD。用量不明保留估算並停止新請求。開關、登入及跨日沿用累計帳本。修改許可須明確批准及以 CAS 審計。
- **歷史試驗許可。** 11月27日紀錄所列窗口12月2日03:17:29（香港時間）到期；保留[原帳本證據](../verification/scene-access-renewal-20261127.json)，不可用歷史金額及次數推定現行許可，不自動續期、重設或加額。
- **診斷與保存。** `operation:status` 只讀安全數值與最近三個固定結果，無取相、預留或推理。以頂層欄位替換結果，保留其他計數。遲到回覆再驗有效帳戶。App 和自家後端不長期保存相片／描述原文。供應商保留政策另核。場景資料不可加入訓練。

[場景 Function](../backend/services/scene-vlm/scene_function.js) · [回覆驗證](../backend/services/scene-vlm/scene_description.js) · [試驗帳本](../backend/services/scene-vlm/scene_trial.js) · [部署與到期紀錄](../verification/scene-100-five-days-20261109.json) · [拒絕分類證據](../verification/scene-content-detail-20261109.json)

<a id="local-route-contract"></a>

## 4. 本機路線、定位與深度

室內導航採用商場路網 schema 10，戶外實錄使用 schema 9。下表的 schema 1–8、固定路線備註及樓層轉換記錄舊版資料契約。[導航入口與現況](FRONTEND-DESIGN.zh-HK.md#current-state)

使用者核對入口並結束戶外任務後，自行開啟室內導航。新任務由使用者選已錄路網及起點，按室內當下的相機及步行證據核對位置。

| 資料 | 讀寫契約 |
|---|---|
| 版本與媒體 | 錄製或明確更新時寫必要 JPEG／路標特徵（iPhone Vision feature print、Android MobileNetV3-small 嵌入），引用綁 SHA、尺寸、保存時間、擷取來源（`avfoundation-back-wide`／`camerax-back`）及特徵版本。普通重行只讀。先驗引用與配額，再寫暫存，最後原子更新 catalog。中斷或額滿保護穩定版本。刪除先立 tombstone 再清各版本與媒體。 |
| 帶標記路線 | `markType`（landmark／junction／door／stairs／lift／toilet）及 `markDirection`（junction 限 left／right／straight）自 schema 4 起支援，schema 5 加入 escalator／ramp／reception／sign。保存時按所含資料使用相容 schema，失敗紀錄最低需要 schema 6，文字備註需要 schema 7，錄音備註需要 schema 8。開發分支可讀 schema 1–8。`1.11.0+29` 可讀至 schema 4，前一個原始碼檢查點可讀至 schema 7。回退前須核對路線版本。沿用 `floorEvidence`、`floorAnchor`、`floorContextAnchor`。復原移除最近成功手動標記及未被引用的媒體，重接路段保持未確認。 |
| 失敗紀錄 | `markFailures` 跟當前草稿或路線版本加密保存。每筆只存標記類型、選填方向、UTC 嘗試時間及固定原因 `capture`／`capacity`，保留最近 64 筆。純失敗紀錄可存草稿。重行只用路標、有效媒體及路段，失敗紀錄供查看。刪除路線時跟隨原有版本清除。 |
| 文字備註 | schema 7 的 `textNote` 隨指定手動標記保存在本機加密路線版本，最多 240 個字元及 1 KiB UTF-8。更新或清空備註隨路線保存。舊版本按既有版本規則保留，刪除整條路線時一併清除。廢除標記同時移除當前版本的備註。備註作文字顯示及按需讀出，定位與路段判定沿用路標、樓層、面向及有效媒體。 |
| 錄音備註 | schema 8 的 `audioNote` 隨指定手動標記保存單聲道 16-bit PCM WAV。iOS 在記憶體收音和播放，路線版本沿用 AES-GCM、裝置檔案保護、原子保存及刪除。每段上限 10 秒及 1 MiB，單一路線版本原始錄音合計最多 4 MiB，加密版本檔案上限 8 MiB，iOS 原生寫入以路線版本用途套用此上限。目錄已存在時可再存新版本，並重新確認檔案保護。錄音編碼內容獨立計入容量，其他 JSON 沿用 256 KiB；磁碟配額計入整個加密檔案。catalog 與 JPEG／feature 的媒體索引沿用現行格式。播放使用該版本的錄音及有效位置確認，取相分析和語音辨識維持各自用途。 |
| 樓層與轉層 | 區分未知、明確確認、沿用及整段核實。沿用引用較早的有效同層確認點，須核實才可啟用。設備入口後作廢當前樓層，出口再確認。矛盾、暫停、背景、保存或重開均撤回當前上下文。有向邊只記已走方向，跨層須有入口、出口、設備及樓層來源。回程另驗。 |
| 觀察與提示 | 普通相機提供路標特徵與 OCR 候選：iPhone 為 Vision feature print＋Vision OCR，Android 為 `mediapipe-mobilenet-v3-small-embedder-v1`（1 − cos 距離，模型 SHA 於載入時核對）＋ML Kit。距離只在同一特徵版本內可比，路線版本的特徵版本與本機不同時回報不相容；Android 閾值為暫定值。路線版本、方向、時序及有效樓層共同約束匹配，錯層、相似出口、過期或特徵不相容時保留未知。正式跨層及障礙提示須按旅程、世代、版本、來源序列及有效期核驗。P0 合成結果適用於工程夾具。 |
| 戶外實錄路線 | 獨立本機庫 `outdoor_routes_v1` 及裝置金鑰。schema 9 保存分段 GPS 經緯度、UTC 取樣時間、水平誤差、有效速度、時長、段內累計距離、缺口及路標。路標引用軌跡位置，選填文字／WAV 沿用原備註格式和各段限制。每路線最多 2,200 軌跡點、1,500 速度樣本、128 路標，非錄音 JSON 上限 512 KiB，加密版本及磁碟配額沿用現有上限。保存與重試沿用 AES-GCM、catalog 原子提交及同一錄製 ID；重行只讀實錄資料。戶外 schema 9 與室內 schema 1–8 各在原有或獨立目錄。 Android（本倉庫 sync.3）已開放：NavigationPlugin.kt 支援 recordedTrack 連續定位（免 Maps Key）、sampledAtMillis 與 API 26+ speed／speedAccuracy，加密庫放於 App 私有目錄 outdoor_routes_v1，待真機驗收。 |
| 商場路網 | 獨立本機庫 `mall_routes_v1` 及裝置金鑰。純同層沿用 schema 10，含跨樓層升降機接駁（`lifts`、`connectors`、出𨋢地標 `exitView` 及 `floorMarkers`）升為 schema 11（舊版 schema 10 拒收跨層資料）。記商場、樓層、站位與面向、已核實的有向路段與有向升降機連接、轉向、封路、店舖 ID／別名及各來向的入口一側。JPEG／Vision 參考檔以 SHA 和擷取資料驗證，每商場最多 64 張參考。店招可選填所在有向路段及拍攝次序。舊店招缺少路段次序時只作店名線索。封路狀態由加密 catalog 原子提交並核對修訂，在錄製歷史滿額時仍可更新。首次另存封路時加密目錄升為版本 2，舊版 App 會提示資料不相容。新程式可讀舊商場目錄及路網內原有的封路紀錄。原有室內 schema 1–8 和戶外 schema 9 照常讀取。 Android（本倉庫 sync.3 起）已開放：沿用 EncryptedRouteStore(mall: true) 存於 App 私有目錄 mall_routes_v1（Keystore 金鑰），RouteCameraPlugin.kt 接入計步器與 MallStillnessWindow 靜止訊號，與 iPhone 特徵不互通，待真機驗收。 |
| 裝置保護 | 路線用 AES-GCM 與獨立裝置金鑰，與待傳照片隔離。iOS 檔案 Complete 保護並排除備份，Keychain 為 WhenUnlockedThisDeviceOnly。Android 金鑰經 `flutter_secure_storage` 以 Android Keystore 保護，App 私有目錄；`allowBackup=false` 並以資料擷取規則排除雲端備份及裝置轉移。重裝、遺失金鑰或換機後的復原無保證，iPhone 與 Android 之間亦無路線匯出或遷移。 |
| 容量與選幀 | JPEG／feature 上限 512／64 KiB。每點四視角、每路線 64 視角、JSON 256 KiB、八版本。磁碟每路線 64 MiB、整庫 256 MiB，計入歷史及暫存。自動取樣試驗約五秒一次，最多留 48 視角並預 16 個手動位置。頻率及選幀門檻待實地校準。 |

[路線格式](../app/lib/route_memory/route_package.dart) · [加密版本庫](../app/lib/route_memory/encrypted_route_store.dart) · [媒體政策](../configs/planning/codex-p3a-storage-20261105.json) · [特徵證據](../verification/codex-p3b-landmarks-20261105.json) · [標記證據](../verification/route-mark-core-20261110.json)

**跨平台路線遷移（設計，未實作）。** 路線版本保存了關鍵幀 JPEG，所以特徵可在目標平台重算，不必重錄：讀取各視角 JPEG → 以本機路標插件重新分析 → 以本機特徵版本寫成新路線版本（舊版本保留作回退）→ 重算的版本回到「資料已齊，可試行」，原有實地驗收不沿用。前提是先有加密的路線匯出／匯入（現時金鑰綁裝置且不可匯出，iPhone Keychain 與 Android Keystore 皆然），並在匯入時重新包裝金鑰。重算前後的相似度閾值不同，相同路標須以另一趟實地重行再驗。

舊版固定路線按資料完整度啟用，供試行。商場導航的實地驗收按已錄樓層、起點來向、分叉及店門核對。[商場驗收規格](FRONTEND-DESIGN.zh-HK.md#mall-shop-navigation)

<a id="8-導航資料與使用說明發佈前草稿重點"></a>

### 地圖、語音與深度資料

- 戶外搜尋／步行路線向 Apple／Google 傳送必要的位置與查詢。路線定位只在前景由使用者啟動，暫停、背景或結束時停止。代理不保存完整座標、路線或軌跡。最近與收藏地點留本機，可清除。按掣才收音，優先裝置端，線上辨識須按當次同意。
- Android 代理僅接 Google Routes 的 WALK 查詢，由 App Check 保護，訪客可用。金鑰留在 Secret Manager。商場導航以本機已錄路網核對室內起點。CSDI 是場地資料研究項目。若接入，查詢限必要位置，須核對座標、樓層映射、署名及快取，私人路線資料留在裝置。 [導航代理](../backend/services/nav-proxy/navigation_routes.js) · [場地範圍](FRONTEND-DESIGN.zh-HK.md#out-of-scope)
- 深度、姿態及局部幾何在手機處理。`hk.pathguide/depth` 接已核 SHA／bytes／類別映射的內置模型，回同 session／時間的框、取樣位置與有效性等。有有效量測才回 `rangeM`／`planeZM`。分數是分類信心，`rangeM` 是框內代表表面的徑向距離。深度不持久寫入路線或上傳。 [裝置端深度介面](../app/lib/depth/depth_session.dart)

<a id="route-landmark-learning"></a>

## 5. 待接的訓練與模型交付

1. **先完成一個可追溯案例。** 人工回報 → 獨立真值與來源分組 → 核准版本及有授權的快照 → 候選 → 獨立比較 → 手機重測 → 關單。每步保留 issue／資料／模型版本，評估失敗回開發。以每位覆核者、問題類別及高風險類別做抽覆。待辦到上限可暫停自動抽樣。私人微調先比較現用、改善共用及私人的額外效益。 [資料與模型驗收](DATASET-REVIEW.zh-HK.md)
2. **快照、排程及 worker。** manifest 固定用途、UID、影像／標註版本、split、coverage、設定及 SHA。用 UID＋快照＋設定去重，以交易取得 lease。A 首版以香港時間 03:00、至少 50 張新增核准圖／三場景作排隊檢查起點，另須達樣本及品質門檻。首版限 A 十類及獲授權回放，B 獨立。worker 固定容器及版本，記心跳、run、checkpoint、optimizer、取消及評估。相同快照才可續跑，改資料開新 run。先驗 mock、預算、時限、權限及取消，付費 GPU 待配置。
3. **舊版固定路線候選。** iPhone 開發分支按每趟開關重用固定路線位置比對的照片和特徵。候選用獨立 Keychain 金鑰、目錄及加密認證範圍，記旅程、路線版本、相機 session／sequence、圖像與特徵 SHA、特徵／前處理版本、原比對和使用者當時所選路標。覆核分開按修訂號保存，可核實、更正、待補資料或拒絕。每趟 12、每條路線 24、全庫 48 個，總量 64 MiB。七日到期即停止讀取，下一次新增或開啟覆核時清理。停用先作廢在途寫入再移除該趟資料。刪路線核對版本後先清除候選並寫刪除標記。普通重行不額外保存照片。記憶補強及另行授權的私人訓練待接。[需求 #19](https://github.com/actiondarr/pathguide/issues/19) · [工程證據](../verification/route-learning-integration-20261120.json)

<a id="4-私人發佈自動更新與回退待實作"></a>

### 私人模型更新與回退

- **模型登記與更新。** 獨立驗收及匯出相容通過後，登記 scope／UID、job、snapshot、模型與映射 SHA／大小、taxonomy、runtime、App 版本及評估版本。核准才提供綁本人、SHA、有期限的下載。裝置前景且相機任務停止時驗 UID、雜湊、映射及相容，試載入後原子切換。可選預先同意自動更新。路標模型特徵空間變更時須重建相容索引，再合併 profile 一起切換。缺合法原圖時保留舊組合。
- **回退與撤回。** 使用者可離線選上一版或內置版本及選填原因，以 UID／scope＋SHA 記拒用。改名的相同內容亦擋。發佈者撤回後停新 offer／下載。已下載裝置重連得知後切回核准版本。切帳號作廢遲到結果及清私人 cache。資料撤回阻止新快照、在途發佈及新下載。已訓練的單圖影響無法精確移除。載入、品質、使用者接受分開記錄。

未來裝置端意圖調度選已驗證能力，按模型包記格式、runtime、語言、SHA、大小與相容性。缺能力時明確降級，雲端途徑另取同意。大型包須顯示容量並可取消、重試及刪除。

<a id="service-acceptance"></a>
<a id="6-後端驗收"></a>

## 6. 驗收與開通條件

| 範圍 | 行為驗收 |
|---|---|
| 身分、照片及覆核 | 驗真實 App Check、跨 UID、舊 epoch、配額、generation、冪等、revision 衝突和撤權。兩名人員用真實案例走覆核、清理及修正閉環。Emulator 合成回歸及真人閘道結果分開。 |
| 本機錄路 | 注入取消、額滿、損壞檔、刪除競爭及前景恢復，核穩定版本和媒體引用。真機驗 Keychain、保護與備份排除。實地流程見前端。 |
| 場景 | 核當次有效許可、資格、重複 ID、用量不明、到期、刪除及遲到結果。狀態讀取無推理。實際語音和畫面品質以測試員結果記錄。 |
| AI 智能閱讀（R1–R4 的後端部分） | 對照實際服務 revision、客戶端模式及回應 schema，分別驗有問題的圖片問答與無問題的完整朗讀；一次明確提交只送當次 JPEG、用途及問題（全文無問題），不附 OCR、錄音或歷史。驗身份、App Check、配額、錯誤格式、引用不符、截斷及逾時；不把部分結果當全文。取消、重拍、離頁、切帳號後遲到結果不可回寫或播報；驗冪等／重複請求及日誌最少化。離線 OCR 為客戶端後備，不觸發雲端請求。記錄實際部署、limits、測試輸入真值及結果；與真機 R1–R4 分開記錄。 |
| 訓練與更新 | 驗快照用途、lease／重試、取消後無發佈、預算不足不排隊、獨立評估及映射相容。跑斷網、重開、空間不足、切帳號、撤回下載及主動回退。 |
| 可理解的服務狀態 | 回傳結構化 stage、reasonCode、可重試／取消及必要進度，由前端本地化與讀屏。輔助科技狀態和偏好只留本機。診斷記去識別 ID、固定錯誤與耗時。 |

<a id="release-process"></a>
<a id="deployment-rollback"></a>
<a id="7-部署設定與版本回退"></a>

## 7. 部署、版本與回退

- iOS 使用相符 Firebase App／bundle ID 及 Google 登入，以 `app/tool/configure_firebase_ios.py` 寫本機配置。正式 App Check 待驗。`app/tool/run_iphone.sh --build-scene-trial` 建私人 Profile 安裝包，載入本機 Firebase／App Check 設定及受版本管理的 `app/config/scene.ios-trial.json`；該 JSON 只含兩個場景開關。
- Android 使用相符 Firebase App／簽署 SHA、受限制的 Maps／Places 金鑰及 Google Play 服務。`NAVIGATION_GOOGLE_ENABLED` 待代理、App Check 及真機通過才開。公開導航前補營運者／聯絡、私隱及條款連結。 [Android 設定範本](../app/config/navigation.android.example.json)
- 後端採用單一 `backend/pnpm-workspace.yaml` 與三個獨立部署 codebase：`nav-proxy`（`256MiB`、高併發、無 `sharp`）、`scene-vlm`（`512MiB`、獨立 `DASHSCOPE_API_KEY`）與 `user-data`（照片／回饋／帳號清理）。`backend` 內 `pnpm run test:unit` 驗三組服務單元測試，`pnpm test` 跑 Firestore／Storage Emulator（Node 22／24、Java 21）。場景部署只需 `firebase deploy --only functions:scene-vlm`，並核 Secret 引用、區域、帳戶及有效許可。
- 工作票通過檢查及覆核 → 提交所涉來源、文件及證據 → 推送 `feature/cross-platform-navigation` 並核遠端 → 標完成。裝機及共用模型版本另提交版本、lockfile、模型與映射，建不可變 tag／Release，核遠端後才安裝／交付。實驗版用 prerelease。手機交付節點依現行已核准工作決定，舊 P2–P5 不再是執行指令；受影響的本機資料保護仍須真機檢查。 [版本規則](../AGENTS.md)
- 回退按 tag、lockfile、模型、資料相容及簽署重建，必要時新增遞增 iOS build。Release 附精確 SHA、驗收、限制及重裝方法。共用產物可存 Git／Release。私人照片、權重及報告留受權限保護的 UID scope，保留歷史版本供本人回退。

<a id="1438-相機前處理修正版github已保存iphone已安裝啟動"></a>
<a id="1427-前端恢復修正的契約與版本已交付試用"></a>

前處理與相機恢復的舊版契約可沿收據追溯。 [1.4.3+8](../verification/release-receipts/app-1.4.3+8.json) · [1.4.2+7](../verification/release-receipts/app-1.4.2+7.json) · [歷次交付收據](../verification/release-receipts/)

<a id="service-plan"></a>

## 8. 開發階段與逐功能計劃

裝機、部署及真人驗收各有證據。導航的任務與交付次序見[前端開發次序](FRONTEND-DESIGN.zh-HK.md#delivery-plan)。

共用 S0–S7 狀態與完成標準集中於[前端開發次序](FRONTEND-DESIGN.zh-HK.md#delivery-plan)，此處只保留後端功能與驗收。

| 功能／階段 | 實現方法、依賴及驗收 |
|---|---|
| B01 帳號與角色／S1–S2 | Google token → 本人 UID／profile → 獨立聯絡資料。由受權 Admin 賦權，驗訪客、跨 UID、token 刷新及撤權。 |
| B02 照片同意／S2 | epoch → 同幀 JPEG → 加密佇列 → 驗 UID、配額及格式 → generation 綁定。驗重送、登出與撤回。 |
| B03 人工覆核／S2 | 工作台＋七個 callable 保留原預測及修訂，雙人全圖 coverage 後核准。配置人員、索引、App Check 及容量後驗真人閉環。 |
| B04 私人快照／S3 | 用本人有效用途的核准版本及有授權回放，凍結來源分組、影像及標註 SHA。驗撤回與同源隔離，改資料建新快照。 |
| B05 排程及去重／S3 | 案例及效益通過後排程，以 UID＋snapshot＋config 去重並驗預算及充分性。測 lease、時限、重複事件。 |
| B06 GPU worker／S3 | 容器、權重與最小 IAM → 預檢、smoke、訓練、心跳及 checkpoint。先驗 mock、取消及超時。 |
| B07 品質門檻／S3 | 候選與現用逐類獨立比較、匯出 parity 及手機測試。核准服務驗版本化門檻，數值以 Dataset 為準。 |
| B08 Registry／S3–S5 | 核准後登記 scope、SHA、namespace、taxonomy、相容及評估。驗 A／B 映射與私人／共用隔離。 |
| B09 下載、更新及回退／S3 | 本人限時 offer → 驗 SHA／映射／端版本 → 閒置切換並留上一版。驗撤回競爭、改名同 SHA、登出及損壞。 |
| B10 撤回、刪除及到期／S2–S3 | epoch／tombstone 封存取再清原圖及問題。加入 worker 後連快照、外部副本、私人權重清理，驗遲到競態。 |
| B11 Android 步行代理／S1 | 固定 WALK／香港／繁中及 App Check、區域 Secret。驗簽署、逾時與配額，iPhone 走 MapKit。 |
| B12 發佈及預算／S0–S6 | 記安全 ID、版本、雜湊、階段、耗時及費用估算。驗遠端 tag／Release 方可裝機，另核真人結果。 |
| B13 室內即時資料／S4 | 同幀深度及物件留手機。按前端真機量尺、對位、失效驗收，序列上傳另取同意。 |
| B14 路線記憶及場地版本／S4–S7 | 商場 schema 10 為遠端基準；跨層擴充現有 `MallMap`／`MallNavigation`，在同一商場路網加入 connector、樓層及出口身份、有向來向及重定位。資料遷移保存舊版，驗相容、加密、重開、錯層及封路，不復活舊固定路線模型。按前端 [CF1–CF4](FRONTEND-DESIGN.zh-HK.md#fyp-cross-floor-delivery) 交付，升降機錄製、修訂、草稿及可重用連接依[前端操作](FRONTEND-DESIGN.zh-HK.md#mall-elevator-recording)；出𨋢實際樓層／地標／朝向須可靠確認；未知不播方向。室內與戶外定位算法獨立，AI 不決定樓層或轉向。 |
| B15 戶外實錄及舊版固定路線契約／S1–S4 | 戶外 schema 9 使用獨立本機庫，保存分段 GPS 及實錄路標。驗重開、版本相容、下一趟重行、讀屏、收音及按需播放。舊版 schema 4–8 保存加密媒體、失敗紀錄及備註，沿用修訂檢查及容量／刪除互鎖。其逐趟候選另用加密庫及覆核修訂。同步待接。 |
| B16 額外登入／S7 | Apple／電話以 Firebase provider linking 維持原 UID。處理登入衝突，驗跨平台、刪除及同 UID 復原。 |
| B17 場景描述及共用 AI／S1 | 重用現有及本機新增 AI 服務，依用途區分閱讀、場景及意圖。Auth／App Check、預算、請求識別、資料最少化、結構驗證與取消；核實部署契約。AI 不直接授權行走安全；智能閱讀先驗 [R1–R4](FRONTEND-DESIGN.zh-HK.md#smart-reading-acceptance)，Android 對齊獨立排期。 |
| B18 本機事件回饋／S1–S2 | 裝置短暫循環紀錄 → 明確保留加密草稿（iOS `route_storage`／Android `feedback_v1` 私有目錄） → 可檢視、加錄音／選相附件及刪除。後端 `user-data` 已實作 `submitFeedback`／`listFeedbackStatus`／`expireFeedbackItems` 及 Firestore 規則並通過 Emulator 驗證；前端 `FeedbackPage` 已接入預設關閉的 `FirebaseFeedbackTransport`（`FEEDBACK_UPLOAD_ENABLED=false`），待正式部署與真機驗收。 |

## 9. 維護與追溯

2026-12-20（本倉庫 `v1.12.2+32-android-sync.7`）：前端 `FeedbackPage` 接入預設關閉的 `FirebaseFeedbackTransport`（`FEEDBACK_UPLOAD_ENABLED=false`，對齊 `submitFeedback` `asia-east2` 冪等收件契約），同步完成 CF3 出𨋢重定位強化與 overlay 靜態門禁補強。[工程驗證](../verification/cf3-feedback-overlay-20261220.json)

2026-12-19（本倉庫 CF2 `v1.12.2+32-android-sync.6`）：擴充 `MallMap`／`RouteDocument` 支援商場跨樓層升降機接駁（schema 11；純同層保持 schema 10 向後相容，並於反序列化拒收 schema 10 夾帶跨層資料），所有出𨋢固定地標視角納入既有的 `viewOwners` 與 SHA-256 媒體校驗。[CF2 工程驗證](../verification/mall-cross-floor-cf2-20261219.json)

2026-12-19（本倉庫 Android 線 `v1.12.2+32-android-sync.5`）：同步上游 `f9663bb..c0c4698`（52 個提交：首頁與導航入口重整、3 秒影格新鮮度、即時辨識「問一下」、1 米內深度表面提示、商場步行狀態暫停及 PR #21 規格更新），保留後端 Multi-Codebase 拆分與全部 Android 移植能力。[Android 同步證據](../verification/app-1.12.2+32-android-sync.5.json)

2026-12-15 規格收尾：補智能閱讀後端驗收及實際部署快照界線，跨層錄路沿用商場資料契約。未執行部署或功能測試；最新本機、服務及真機證據需另核。

2026-12-15 文檔整理：分開現行規格、本機未同步紀錄及歷史證據；本次僅文檔，不表示功能修改、測試重跑、部署或真機驗收。

2026 年 12 月 8 日按已確認的導航範圍更新本機資料契約說明。室內導航採用商場路網 schema 10，原有固定路線和轉層屬舊版契約。[前端現況](FRONTEND-DESIGN.zh-HK.md#current-state)

2026 年 12 月 4 日完成後端架構優化（tag `v1.12.2+32-android-sync.4`）：將原單體 `backend/functions/` 依職責拆分為 `services/nav-proxy`（純代理，移除 `sharp`、256MiB）、`services/scene-vlm`（獨立 Qwen 密鑰與帳本，移除 `function_entry.js` 環境變數繞道）與 `services/user-data`（抽出共用 `auth_guard.js`），合併為單一 `backend/pnpm-lock.yaml`；並實作預設關閉的 `submitFeedback`／`listFeedbackStatus`／`expireFeedbackItems`（含 `firestore.rules` 本人唯讀規則、`feedback_attachments/{uid}/` 隨帳號刪除清理與 `expiresAt` 索引）。全套 66 項後端單元測試＋19 項 Firestore／Storage Emulator 規則與函式測試（合計 85 項）全部通過。[後端架構證據](../verification/backend-architecture-20261204.json)

2026 年 12 月 4 日（本倉庫 Android 線 sync.3）移植 F26 戶外實錄定位契約（`recordedTrack`、`sampledAtMillis`、`speed`/`speedAccuracy`）與商場同層搵舖步行／靜止感測（`ACTIVITY_RECOGNITION`、`MallStillnessWindow.kt`、`RouteCameraPlugin.kt`、`RouteLandmarkPlugin.kt` `includeText`），並開放 Android 入口。未連真機，待實地驗收。[Android 移植證據](../verification/app-1.12.2+32-android-sync.3.json)

2026 年 12 月 4 日（本倉庫 Android 線）再跟進上游 `feature/cross-platform-navigation` 至 `f9663bb`（`v1.12.2+32-android-sync.2`），合入商場路網（`mall_routes_v1`、schema 10、catalog v2，Android 入口維持隱藏）與閱讀文字改進；`EncryptedRouteStore.open(mall: true)` 已沿用跨平台加密庫及 Windows 鎖檔修正。真機未連，待裝機實測。[Android 同步證據](../verification/app-1.12.2+32-android-sync.2.json)

2026 年 12 月 4 日（本倉庫 Android 線）同步上游 `1.12.2+32`，補齊 Android 本機回饋加密儲存（App 私有目錄 `feedback_v1`＋Keystore 金鑰）及 `MenuPlugin.pickFeedbackPhoto` 選相壓縮契約。真機未連，待裝機實測。[Android 同步證據](../verification/app-1.12.2+32-android-sync.1.json)

2026-12-03 商場分叉路網採獨立 AES-GCM 本機庫，沿用 iPhone 檔案保護及裝置專用金鑰。錄製版本保存路網和店招次序。封路獨立寫入加密目錄並沿用修訂檢查，開啟時一併讀取現行狀態、路網版本與參考檔。真機保護及現實商場驗收另記。[工程驗證](../verification/mall-shop-navigation-20261203.json)

2026 年 11 月 27 日記錄本機回饋的保存、附件及待送契約。此功能未開通生產收件。[工程驗證](../verification/outdoor-replay-feedback-20261127.json)

2026 年 11 月 27 日重開私人場景試驗窗口，核對服務、帳本更新前提及更新後政策。無部署或推理請求。[場景許可紀錄](../verification/scene-access-renewal-20261127.json)

2026 年 11 月 27 日補入戶外實錄路線的裝置資料契約。軌跡與快捷路標只留裝置，加密、寫入重試及重開已做工程驗證，裝置及實地接受另記。[工程驗證](../verification/outdoor-route-recording-replay-20261127.json)

2026 年 11 月 21 日補上私人場景 Profile 建置入口及共用開關配置。雲端試驗許可沿用既有獨立核准流程。

2026 年 11 月 20 日修正 iOS 既有版本目錄重用及加密錄音版本寫入，保留原有 catalog 原子切換和資料格式。

2026 年 11 月 20 日更新本機候選的上限、收集與覆核資料流、刪除互鎖及到期規則。[工程證據](../verification/route-learning-integration-20261120.json)

2026 年 11 月 20 日準備 `1.12.0+30` iPhone 工程預發版，內置模型及映射沿用 `1.11.0+29`。回退前須確認路線 schema 5–8 的相容性。

2026 年 11 月 20 日記錄通用 OCR 及菜單的同圖資料流與本機暫存。[工程證據](../verification/general-text-reading-20261120.json)

2026 年 11 月 20 日記錄 schema 8 的錄音格式、本機加密、容量及舊版讀取界線。[工程證據](../verification/route-audio-notes-20261120.json)

2026 年 11 月 20 日補記「閱讀文字」的本機暫存及清除條件。

2026 年 11 月 20 日記錄 schema 7 的文字備註與標記關聯、容量和讀取規則。[工程證據](../verification/route-text-notes-20261120.json)

2026 年 11 月 20 日記錄 schema 6 的失敗紀錄欄位及容量、草稿、刪除和舊版讀取規則。[工程證據](../verification/route-mark-failures-20261120.json)

2026 年 11 月 20 日記錄更多設施標記採 schema 5，以及舊版讀取界線。[工程證據](../verification/route-more-marks-20261120.json)

2026 年 11 月 20 日補記重行從現有 schema 4 讀取標記及方向的條件。重行沿用本機版本及媒體讀取契約。[工程證據](../verification/route-replay-marks-20261120.json)

2026 年 11 月 20 日補記路線版本啟用與真人重行驗收的關係。

2026-11-20 依程式、舊規格與最近收據整理。保留同意、覆核、保留期、路線相容、模型回退及發佈的有效規格。已到期的場景窗口按歷史許可標示。歷史逐版結果與診斷可從 Git 及 [verification](../verification/) 追溯。 [上一次整理證據](../verification/docs-current-cleanup-20261110.json)
