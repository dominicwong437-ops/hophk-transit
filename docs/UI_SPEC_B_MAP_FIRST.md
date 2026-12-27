# HopHK Transit — UI Redesign Stage 0 Spec（B Map-First 改進版）

- **狀態：** `IN REVIEW`（只限規格文件；**未改任何 Flutter 程式碼**）
- **參考基線：** 僅檢視 `dominicwong437-ops/hk-commute-src` **檔案清單／功能結構**（**零程式碼複製**、**零 geometry 複製**、**無 Stitch 安裝**）
- **預設語言：** 繁體中文（香港用語；英文站名／路線編號作輔助顯示）
- **無障礙基準：** 支援 T23 長者大字模式（`max(system, 1.4x)` + 高對比主題），所有可點擊元件最小 `48×48dp`

---

## 1. `hk-commute-src` 功能清單對照與改進重點（**只作功能參考，零複製程式碼**）

透過 GitHub tree 檢視之 `hk-commute-src` 畫面／元件：
- `lib/screens/`: `transit_home_page.dart`, `nearby_map_screen.dart`, `route_search_screen.dart`, `route_detail_screen.dart`, `walk_leg_map_screen.dart`, `traffic_news_screen.dart`
- `lib/widgets/`: `planner_search_card.dart`, `route_option_card.dart`, `route_leg_timeline.dart`, `mtr_status_panel.dart`, `ferry_timetable_section.dart`, `settings_sheet.dart`, `hk_map_tiles.dart`, `top_toast.dart`, `transport_mode_pattern.dart`

### 1.1 HopHK B Map-First 關鍵改進
| 範圍 | `hk-commute-src` 痛點／限制 | HopHK B Map-First 改進 |
|---|---|---|
| **首頁資訊層次** | 地圖與路線規劃分散於多個獨立頁面（`transit_home_page`、`nearby_map_screen`），需要額外跳頁 | 合併為 **B Map-First 首頁**：上方簡潔無雜訊地圖（離線可用網格／自選 `pmtiles`），下方可拖曳 **附近班次面板**（即時 ETA + 步行距離/時間 + 營辦商色塊） |
| **數據狀態與首次啟動** | 若未更新資料易見空白或舊版資料，更新入口隱蔽 | 內建 **First-Launch 自動下載進度條與重試流程**，搜尋空狀態亦直接顯示目前 `data_version` 與一鍵更新按鈕 |
| **路線幾何誠實標示** | 混合顯示幾何與直連 | 統一使用 `RouteShapeMapCard`：`csdi` 實線顯示；`schematic`／缺表回退改用**虛線 + `示意路線` 標籤**，並固定列出 CSDI TNC cl.3 署名 |
| **ETA 可信度** | 過期／靜態時間容易與即時到站混淆 | 每張 ETA 晶片均帶狀態標示：**`即時`**（綠）、**`班次`**（灰藍）、**`已過期`**（灰暗 `>120s`）、**`離線`**（虛框） |
| **設定與離線包管理** | 全部塞入單一 `settings_sheet.dart`，易顯擁擠 | 拆分為清晰獨立頁：**離線地圖及資料管理**、**設定**、**提醒**、**關於及授權** |
| **步行估算透明度** | 未清楚交代過馬路／樓梯時間 | 行程詳情把 `crossingPenaltySec` / `verticalPenaltySec` 摺入清晰的步行時間與提示（如「含過馬路／上落」），配合個人步速換算 |

### 1.2 明確剔除功能（Doll 已排除 — **嚴禁納入**）
- ❌ 交通費補貼計算（Subsidy）
- ❌ 桌面小工具（Home Widget）
- ❌ 無障礙專用模式（Barrier-free mode）
- ❌ 語音搜尋（Voice search）
- ❌ 分享行程（Share journey）

---

## 2. 導覽架構（Bottom Navigation — 4 個主分頁）

維持最多 4 個底部主分頁，確保單手操作及長者大字模式不擠迫：

| 分頁 | 繁體中文標籤 | Icon | 對應頁面 |
|---|---|---|---|
| 1 | **附近** | `Icons.map_outlined` / `Icons.map` | Page 1：Home（B Map-First） |
| 2 | **規劃** | `Icons.directions_outlined` / `Icons.directions` | Page 5：Journey Planner |
| 3 | **搜尋** | `Icons.search` | Page 2：Search |
| 4 | **收藏** | `Icons.star_outline` / `Icons.star` | Page 7：Favourites / Saved |

**次級頁面入口（不佔 Bottom Nav）：**
- **Page 3（Route Detail）**：由「搜尋／附近／站點到站／收藏」點選路線進入
- **Page 4（Stop ETA）**：由「附近地圖／收藏／搜尋站點／路線詳情站點」進入
- **Page 6（Journey Result Detail）**：由「規劃」點選建議行程進入
- **Page 8（Reminders）**：首頁／規劃 AppBar 鈴鐺圖示（有啟用提醒時顯示小紅點）及「收藏」捷徑進入
- **Page 9（Offline Map & Data Manager）**：「設定」主入口，或首次啟動／空狀態「更新資料」按鈕直達
- **Page 10（Settings）**：首頁／收藏右上角齒輪圖示進入
- **Page 11（About / Licences / Attribution）**：「設定」底部入口及各頁面 `ⓘ` 資訊按鈕進入

---

## 3. 設計系統 Tokens（沿用並延伸 `HopHkTheme`）

### 3.1 色彩與對比（WCAG AA `>= 4.5:1`）
| Token | 淺色模式 | 深色模式 | 用途 |
|---|---|---|---|
| `primaryInk` | `#0F2D46` | `#7DD3FC` | AppBar（淺）／主要強調色 |
| `accentTeal` | `#00796B` | `#2DD4BF` | 主要操作按鈕、即時指示 |
| `surfaceBg` | `#F5F7FA` | `#0B1220` | 頁面底色 |
| `cardSurface` | `#FFFFFF` | `#162032` | 卡片、Bottom Sheet |
| `cardBorder` | `#E2E8F0` | `#263449` | 卡片邊框（高對比模式下改用 `#475569` `1.5px`） |
| `textPrimary` | `#0F172A` | `#F1F5F9` | 主標題、到站分鐘 |
| `textSecondary` | `#475569` | `#CBD5E1` | 副標、目的地英文、距離 |
| `etaLiveBg / Fg` | `#E6F4EA / #137333` | `#0F3824 / #86EFAC` | 即時 ETA 晶片 |
| `etaSchedBg / Fg` | `#EFF6FF / #1E40AF` | `#1E293B / #93C5FD` | 預計班次晶片 |
| `etaStaleBg / Fg` | `#F1F5F9 / #64748B` | `#1E293B / #94A3B8` | 過期（`>120s`）／離線 ETA 晶片 |
| `warnBg / Fg` | `#FEF3C7 / #92400E` | `#451A03 / #FCD34D` | 颱風／交通特別消息／緊迫轉車 |
| `errorBg / Fg` | `#FEE2E2 / #991B1B` | `#450A0A / #FCA5A5` | 停航／服務暫停／更新失敗 |

### 3.2 營辦商色塊（與現有 `HopHkTheme.operatorColor` 一致）
- `KMB` / `KMB+CTB`: `#C62828`（白字）
- `LWB` / `LWB+CTB`: `#E65100`（白字）
- `CTB`: `#F59E0B`（深字 `#1E293B`）
- `NLB`: `#0284C7`（白字）
- `GMB`: `#15803D`（白字）
- `MTR`: `#A6192E`（白字）
- `AEL`: `#007078`（白字）
- `LRT`: `#B45309`（白字）
- `MTR_BUS` / `LRTFeeder`: `#4F46E5`（白字）
- `TRAM`: `#047857`（白字）
- `FERRY`: `#0369A1`（白字）

### 3.3 間距、圓角與字體級距
- **間距格點：** `4 / 8 / 12 / 16 / 20 / 24 dp`；頁面水平內距 `16dp`；卡片內距 `14–16dp`。
- **圓角：** 卡片與輸入框 `12dp`；路線徽章 `10dp`；ETA／篩選晶片 `8dp`；Bottom Sheet 頂部 `20dp`。
- **字體（繁體中文優先，數字啟用 `tabularFigures`）：**
  - 頁面標題：`18sp` SemiBold
  - 路線編號：`15–16sp` ExtraBold
  - 到站倒數：`18–20sp` Bold（單行不截斷）
  - 內文／站名：`15sp` Regular–Medium
  - 輔助／距離／署名：`12sp`（大字模式下跟隨系統縮放，最小 `10sp` 只用於地圖版權註記）

---

## 4. 首次啟動流程（First-Launch Flow）

確保「**零空白畫面**」與清楚的進度回饋：

1. **偵測 DB 狀態**：啟動時立即載入現有可用 DB（或內建 sample/fixture 狀態）。
2. **自動下載橫幅／對話框**（無網路或尚未完成初次更新時顯示）：
   - 標題：`正在下載最新交通資料`
   - 內文：顯示進度條、已下載大小（MB / 總大小）與預期版本（`data_version`）
   - 動作：`稍後再試`（退回目前可用版本，顯示提示晶片 `目前使用範例資料`）
3. **失敗重試狀態**：
   - 訊息：`下載失敗，請檢查網絡連線`（顯示簡短原因，如逾時／簽章驗證失敗）
   - 動作：`重試` / `離線使用`
4. **完成狀態**：自動切換至新 DB（原子替換 + Ed25519 驗證），以頂部輕提示顯示 `已更新至最新資料（YYYY-MM-DD）`。

---

## 5. 11 頁逐頁規格（B Map-First）

### Page 1 — 首頁：附近（Home — B Map-First）
- **版面：** 上方佔約 `45%` 高度的簡潔無雜訊地圖（預設 Option E 離線網格，已下載則載入 `map-v1` `.pmtiles`）；下方為可拖曳／捲動的 **附近班次面板**（收合 `40%`／展開 `82%`）。
- **地圖控制（右上角最多 3 個圓鈕）：** 定位我位置、模式篩選（全部／巴士／小巴／港鐵／電車／渡輪）、離線圖層提示晶片。
- **班次面板內容：** 每張卡片顯示營辦商路線色塊、方向目的地、步行距離與換算分鐘（如 `步行 180m · 約 3 分鐘`）、以及最多 3 個即時 ETA 晶片。
- **狀態：** 未授予定位權限時顯示預設港島中環中心點 + 輕提示按鈕 `開啟定位`；無即時 ETA 顯示 `預計班次`／`僅供參考`。
- **排除項：** 無補貼卡片、無語音按鈕、無無障礙模式切換。

### Page 2 — 搜尋（Search）
- **頂部：** 單一統一搜尋欄（佔位字：`搜尋路線、車站或地點`），支援 2 字中文模糊搜尋（`stop_alias` LIKE）及地址搜尋（ALS / LandsD Location Search，節流 `>=350ms`）。
- **預設未輸入區：**
  - `最近搜尋`（最多 6 筆，可一鍵清除）
  - `熱門地點／樞紐`（中環、尖沙咀、旺角、銅鑼灣、沙田等）
- **結果分組：** `路線`、`車站`、`地點`（標示來源署名）。
- **空狀態／找不到結果：** 清楚顯示 `找不到相符結果`，並於下方卡片列出目前 `data_version` + 一鍵按鈕 `更新交通資料`（直達 Page 9）。

### Page 3 — 路線詳情（Route Detail）
- **頂部摘要：** 路線徽章、起終點中英文、即時/靜態晶片、票價範圍、站數、收藏星號按鈕。
- **方向切換：** 橫向 `ChoiceChip` 切換往返方向（如 `往 尖沙咀碼頭` / `往 竹園邨`）。
- **地圖預覽（`RouteShapeMapCard`）：** 固定精簡高度（`170dp`），顯示在站點清單上方：
  - `source_type == 'csdi'`：**實線**，不顯示示意標籤
  - `source_type == 'schematic'` 或缺表回退：**虛線** + **`示意路線 · Schematic`** 標籤
  - 底部固定列出 `Route geometry: Government of HKSAR / CSDI Portal / Transport Department`
- **有序站點清單：** 垂直清單顯示序號、站名、分段車費提示（如有）、即時 ETA 徽章，點選進入 Page 4（Stop ETA）。
- **底部摘要列：** 首尾班車時間（按平日／星期六／假日切換）。

### Page 4 — 站點到站（Stop ETA）
- **頂部：** 站名（中／英）、營辦商／站編號、步行距離、收藏此站按鈕、右上角手動重新整理按鈕（附 `更新於 X 秒前`）。
- **分組與排序：** 預設按 `最快到站` 排序，可切換 `路線編號`／`營辦商`。
- **ETA 晶片：** 依狀態顯示 **`即時`**、**`班次`**、**`>120s 已過期`**（灰暗處理，不隱藏）、或 **`僅供靜態時刻表`**（如未有 Tier-A ETA 的渡輪路線）。
- **署名提示：** 如含電車即時時間，於清單底部顯示 HK Tramways 資料來源說明。
- **60 秒前景自動更新：** 僅於畫面可見時每 60 秒重新整理；背景零輪詢。

### Page 5 — 行程規劃（Journey Planner）
- **輸入卡：** 起點、終點（統一搜尋器，支援車站／地點）、一鍵對調按鈕（保留所選時間）。
- **精簡條件列：**
  - 出發／抵站／`現在出發` 選擇器
  - `惡劣天氣` 切換晶片（影響戶外步行權重）
  - 個人步速提示（如 `步速 1.2 m/s`，點選可往 Page 10 調整）
  - 樂悠卡模式晶片（若開啟顯示 `兩蚊兩折` 說明）
- **排序晶片：** `最快`、`最少轉車`、`最平`、`少行路`。
- **特殊橫幅：** 偵測 TD 特別交通消息或天文台八號或以上信號時，於結果上方顯示簡潔可展開警告橫幅。
- **結果預覽卡：** 總時間、總車費（含已知／未明標示）、轉車次數、路線徽章串、預計抵站 `HH:MM`、緊迫轉車警示（`時間緊迫`）。

### Page 6 — 行程結果詳情（Journey Result Detail）
- **頂部摘要：** 總時間、預計抵站時間、`最遲出門 HH:MM`（Leave-by）、總車費明細（分程實付金額 + 若適用列出 BBI 節省參考）。
- **逐程時間軸：**
  - **步行段：** 清楚顯示總距離與換算時間，把 `crossingPenaltySec` / `verticalPenaltySec` 摺入步行估算並附簡短註記（如 `含過馬路／天橋或樓梯`）。
  - **港鐵轉乘／出入口提示：** 若有 `mtr_exit` 資料，顯示 `X 出口 · 約 N 分鐘步行`（缺資料誠實顯示 `出口（估算）`）。
  - **乘車段：** 營辦商路線徽章、上落站名、站數、預計乘車時間、船隻類型（快船／普通船／豪華位，如適用）。
- **底部行動列（雙按鈕）：**
  - `設定落車提醒`（建立下車站提醒）
  - `設定出門提醒`（依 Leave-by 時間建立提醒）
- **排除項：** 無分享按鈕（No Share Journey）。

### Page 7 — 收藏（Favourites / Saved）
- **通勤捷徑卡（頂部雙卡）：** `回家`、`返工`（使用者自行綁定常用車站或地點，一鍵跳入 Page 5 規劃）。
- **已釘選車站：** 顯示站名、營辦商標籤及快速進入 Page 4。
- **已釘選路線：** 顯示路線色塊與目的地，快速進入 Page 3。
- **空狀態：** 簡潔提示 `暫無收藏，點選路線或車站的星號即可加入`。

### Page 8 — 提醒（Reminders）
- **啟用中提醒清單：** 分類顯示 **落車提醒**（路線、目標站、狀態：GPS 距離偵測中／地下鐵時間估算中）與 **出門提醒**（出發時間、剩餘倒數）。
- **操作：** 每張卡片提供 `取消` 按鈕；右上角／開發測試區提供 `發送測試通知` 按鈕確認通知權限與震動正常。
- **權限提示橫幅：** 若未授與通知權限或精準鬧鐘受限，顯示單行提示與 `前往設定` 按鈕。

### Page 9 — 離線地圖及資料管理（Offline Map & Data Manager）
- **離線地圖包（`map-v1` HK Protomaps v4 `.pmtiles`）：**
  - 狀態卡：版本、縮放範圍（`z10–z15`）、大小（`37.1 MB` / 上限 `40 MB`）、目前狀態（`未下載` / `下載中 %` / `已就緒` / `損毀需重試`）。
  - 按鈕：`下載離線地圖`、`刪除離線地圖`（釋放空間後自動退回 Option E 離線網格，零中斷）。
  - 註記：`© OpenStreetMap contributors · Basemap © Protomaps (ODbL 1.0)`
- **交通資料庫（Transit DB）：**
  - 顯示目前 `data_version`、`schema_version`、上次更新時間及來源標籤（正式／範例資料）。
  - 按鈕：`檢查並更新資料`（顯示進度條與失敗重試）。
  - 含 **首次啟動自動下載橫幅規格**（見第 4 節）。

### Page 10 — 設定（Settings）
- **權限與通知狀態：**
  - `通知權限`（已開啟／未開啟）+ `前往系統設定` 按鈕
  - `精準鬧鐘狀態`（可用／系統限制，自動降級為非精準鬧鐘）
- **個人化規劃參數：**
  - `步行速度`（`0.6–2.0 m/s` 下拉／步進，預設 `1.2 m/s`）
  - `天氣模式`（自動／晴朗／惡劣天氣）
  - `樂悠卡兩蚊兩折`（預設跟隨大字模式，可手動覆寫）
- **顯示設定：**
  - `外觀主題`（跟隨系統／淺色／深色）
  - `長者大字模式`（`1.4x` 字體下限 + 高對比邊框）
  - `語言`（繁體中文預設／English）
- **快捷入口：** `離線地圖及資料管理`（Page 9）、`關於及授權`（Page 11）。

### Page 11 — 關於及授權（About / Licences / Attribution）
- **應用程式版本：** `versionName`、`versionCode`、目前 `data_version`。
- **完整開源與政府資料署名單（逐項列出）：**
  - **路線幾何：** `Route geometry: Government of HKSAR / CSDI Portal / Transport Department`（CSDI TNC cl.3，`td_rcd_1638844988873_41214`, `td_rcd_1697082463580_57453`）
  - **港鐵出口及行人設施：** `Source: Government of HKSAR / CSDI Portal / Lands Department`（CSDI TNC cl.3）
  - **離線地圖包：** `© OpenStreetMap contributors · Basemap © Protomaps`（ODbL 1.0 / BSD-3-Clause）
  - **即時到站／特別交通消息／地址搜尋：** DATA.GOV.HK Terms / 各營辦商資料聲明（含 HK Tramways `B_eta_exception` 標示）
  - **社群轉乘資料（如有載入）：** `© 香港巴士大典 / 香港鐵路大典 contributors (CC BY-SA)`

---

## 6. 待 Doll 確認的開放 UX 決定（實作 Stage 1 前確認）

1. **首頁預設地圖層級：** 預設中心點未授予定位權限時，用 `中環（22.2819, 114.1581）` 還是上一次瀏覽位置？
2. **首頁班次面板預設高度：** 維持 `45% 地圖 / 55% 列表`（方便即時讀時間），還是 `60% 地圖 / 40% 列表`？
3. **回家／返工卡片：** 是否允許未設定時在「收藏」頁保留兩個空位卡片引導設定？
4. **深色模式優先序：** UI Stage 1 先做淺色 + 高對比大字模式，還是同期支援深色模式 Tokens？
