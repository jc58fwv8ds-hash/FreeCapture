# 表示核 棚卸し（Phase 1）と DisplayCoordinator 設計（Phase 2）

2026-12-27、表示核担当。個別修正は行わない（指示どおり）。対象は main.swift の表示系フィールド・ウィンドウ・消去経路の全数、および関連する
`Sources/GTAOverlay/{OverlayWindow,ReadingOverlay,ReadingPanel,BookReader,PlateTracker,ReadingDisplayState}.swift`。
`docs/display-lane-audit` 系の addendum 68/75/76/78/79（個別修正）はこの棚卸しの前提として読み込み済みだが、ここでは個々のバグではなく
「誰が何を表示し、誰が消す権限を持つか」の全体図を作る。

## 0. ウィンドウ一覧

| 変数 | 型 | 用途 | クリックスルー | 生成/破棄 |
|---|---|---|---|---|
| `preview` | `NSWindow` | 映像プレビュー本体。オーバーレイ群の座標基準（`alignOverlay`） | — | `beginInput`/`stopInput` |
| `overlay` | `OverlayWindow`（OverlayWindow.swift） | 字幕翻訳の1枚プレート | ○ | `beginInput`/`stopInput` |
| `readingOverlay` | `ReadingOverlayWindow`（ReadingOverlay.swift） | **4つの排他モードを1インスタンスが共用**: ゲームプレイ中チップ(`show(blocks:)`)／電話プレート／メニューカバープレート／メッセージカードプレート(`showPlates(_:)`) | ○ | `beginInput`/`stopInput` |
| `instructionOverlay` | `ReadingOverlayWindow`（同クラス、別インスタンス） | 指示・プロンプトチップ専用。`readingOverlay` とは完全に別系統の配管 | ○ | `beginInput`/`stopInput` |
| `readingPanel` | `ReadingPanel`（ReadingPanel.swift） | 右上の一覧パネル。現行コードでは実質「電話プレートに収まらなかった分」のオーバーフロー表示のみが `.show()` を呼ぶ唯一の経路（note 0733 以降、カバー/チップ方式に主役を譲った名残） | × | `main.swift:4116` 付近で遅延生成、以後使い回し |
| `bookReader` | `BookReaderWindow?`（BookReader.swift） | 本・雑誌の2段組ビュー。`readingOverlayShown`/`readingShownFingerprint` 等 AppDelegate 側のスタンプとは独立に、内部状態（`entries`/`expected`/`pageIndex`）と `isVisible` で自己完結 | × | 初回 `maybeAutoRead` で遅延生成、以後使い回し |
| `controlWindow` | `NSWindow` | アプリ操作UI。映像オーバーレイではない（本棚卸しの対象外として記録のみ） | × | `applicationDidFinishLaunching` |

`readingOverlay` と `instructionOverlay` は**同じ Swift 型の別インスタンス**であり、型自体は「今どのモードで表示中か」を知らない。モードは
`presentReading`（main.swift:6034）のどの分岐を通ったかで決まるだけで、ウィンドウ側に保護はない。

## 1. 表示フラグ一覧（「今何が出ているか」を保持する状態）

### 1.1 字幕レーン
字幕には専用の `Shown` フラグが無く、`overlay.isVisible` と以下のミラー変数のみで構成される。
- `displayedSubtitleText`（main.swift:6845, `noteSubtitleShown`/`noteSubtitleCleared` で更新、録画焼き込み用ロック付き）
- `lastSubtitleForContext`（:373）／`lastDisplayAt`（:403）／`minimumHold`（:393）

### 1.2 読む/メニュー/電話/本チップ・レーン（相互に絡み合う多重スタンプ）

| フィールド | 行 | 意味 | 書く経路 | 読む経路 |
|---|---|---|---|---|
| `readingOverlayShown` | 1044 | `readingOverlay` **または** `bookReader` のどちらかが出ている（本モードも true にする。ウィンドウ別の区別はこのフラグ単体では付かない） | 5箇所（手動読み取り、自動読み取り完了、`showPhone`、`handleMessageCard`、`clearReadingDisplay`/`clearPlates`） | `revalidateReadingChips`, `hideAllOverlays`, `maybeAutoRead`, `windowDidMiniaturize` 等多数 |
| `autoReadOverlayShown` | 1228 | 上記のうち**自動**経路が出した分だけ true（手動 `translateScreen` は立てない） | 自動読み取り完了、`showPhone`、`clearReadingDisplay`/`clearPlates` | onResult のダイアログ優先クリア判定（:1712）、`maybeAutoRead` の継続判定 |
| `readingPanelAutoShown` | 1231 | 名前に反して「`ReadingPanel` ウィンドウが見えている」ではなく「自動読み取りが何らかの表示を出した」の意味で使われている（§3-A 参照） | 自動読み取り完了時に常に true、phone 分岐内でも再設定 | `hideAllOverlays`, `clearReadingDisplay`, `maybeAutoRead` の jaccard 継続判定, `stopInput` |
| `readingShownFingerprint` | 4360 | 現在表示中コンテンツの行＋量子化座標フィンガープリント。**手動/自動/reconcileMenu/showPhone/handleMessageCard の5経路全てが書く**唯一の「表示内容」照合キー | 上記5経路 | `revalidateReadingChips`（空なら `autoReadShownFingerprint` にフォールバック） |
| `autoReadShownFingerprint` | 1226 | `readingShownFingerprint` とは**別アルゴリズム**（`screenFingerprint`＝走査ブロック全体）の「同じ画面か」判定キー。自動読み取りの維持専用 | 自動読み取り完了のみ | `revalidateReadingChips` のフォールバック元 |
| `lastAutoReadFingerprint` | 1223 | 第3のフィンガープリント。走査時点の `screenFingerprint` を保持し、`maybeAutoRead` 自身の「この画面はもう処理済みか」の重複排除ゲート専用 | `maybeAutoRead` 各分岐、`clearReadingDisplay`/`clearPlates` | `maybeAutoRead`（`fingerprintMatches`） |
| `autoReadShownTexts` | 413 | 小文字化した行集合（jaccard/containment用）。上記3つのフィンガープリントとも別物 | 自動読み取り完了、`reconcileMenu`、`showPhone`、`handleMessageCard`、`clearPlates` | `maybeAutoRead` の継続/クリア判定 |
| `messageCardShownKey` / `messageCardShownResults` | 4363/4368 | メッセージカード専用の「現在プレート中」スタンプとドリフト補正用ブロック | `handleMessageCard`、`clearReadingDisplay`/`clearPlates` でクリア | `handleMessageCard` 自身の早期リターン＋ドリフト再描画 |
| `phoneShownKeys` / `phoneShownBounds` | 388/5607 | 電話プレート専用の「現在プレート中」メモリキー＋ドリフト補正用座標 | `showPhone`、`clearReadingDisplay`/`clearPlates` | `reconcilePhone`、`revalidateReadingChips`（phone 短絡） |
| `menuShownBounds` | 5617 | メニューカバー専用のドリフト補正用座標。`platedKeys` と同じキー方式だが別辞書 | `addPlates`（増分）、`presentReading` メニュー分岐（全量差し替え） | `maybeAutoRead` のドリフト検出 |
| `platedKeys` | 5601 | 「すでに訳してプレート済み（またはスキップ確定）」の重複排除キー集合。電話とメニュー両方で共用 | `presentReading`（電話/メニュー分岐）、`addPlates` | `maybeAutoRead`（`matchMemoryKey`） |
| `retryCounts` | 5602 | `addPlates` の再試行回数。全量レイアウト時にリセット | `addPlates`、`presentReading` | `maybeAutoRead` |
| `lastPhoneContact` | 5603 | 電話プレートの連絡先名メモリ | `presentReading` 電話分岐 | 同分岐内 |
| `readingMismatchCount` | 4372 | `revalidateReadingChips` 自身の連続不一致カウンタ（14回でクリア） | 同関数 | 同関数 |
| `autoReadMismatchCount` | 1227 | 宣言と「0 に戻す」代入（main.swift:3730）のみが存在し、**インクリメントも読み出しも一切ない**＝死んだ変数 | `maybeAutoRead` 完了時に 0 を書くのみ | 無し |

### 1.3 指示（instruction）チップ・レーン — 独立した三状態マシン

`candidate`（画面上で見えているがまだ安定していない）→ `translating`（翻訳要求中）→ `shown`（チップ表示中）の3状態を、
それぞれ**別の文字列変数**で保持する設計（第3回レビュー P1-07 による意図的な分離）。

- `instructionCandidateText`（1181）／`instructionTranslatingText`（1190）／`instructionShownText`（1191）＋`instructionShownResults`（1197、ドリフト再描画用）
- `instructionOverlayShown`（1046）— ウィンドウ可視性。上記テキスト状態とは別物（addendum 68 のバグは、この可視性とテキスト一致判定だけで「表示継続」と判断し、座標のドリフトを見ていなかったことが原因）
- `instructionBounds`（412、他ウィンドウが「避けるべき領域」として参照する現在のチップ座標）／`instructionObstacles`（409、このウィンドウ自身が配置時に避けるべき生OCR座標。目的が逆向きの2つの座標配列）
- `instructionMissCount`（1204）／`instructionBusySince`（4375）／`instructionRequestID`（1203、UInt64の要求ID。ABA競合対策）

## 2. 画面種別シグナル（表示のゲートに使われる、display-flag ではない周辺状態）

いずれも独立したタイマー/フラグで、統一された権威は無い。

- `screenKindTracker`（`ScreenKindTracker`、main.swift:4412、実体は `ReadingDisplayState.swift`）— addendum 53 で導入された**唯一のデバウンス済み**判定（2スキャン一致で確定）。ただし phone/book の2値しか持たない。
- `menuScreenActiveUntil`/`menuScreenActive`（4381/4382）— メニュー用の独自タイマー（3秒延長式）。`screenKindTracker` には乗っていない。
- `lastSystemScreenAt`/`systemScreenRecent`（4391/4392）、`lastPhoneScreenAt`/`phoneScreenRecent`（4399/4400）、`lastBookScreenAt`/`bookScreenRecent`（4406/4407）— いずれも「最後に見た時刻からの経過秒数」方式の独自タイマー。`phoneScreenRecent`/`bookScreenRecent` は `screenKindTracker` と**内容的に重複**しているが別実装（`screenKindTracker` はデバウンス済み2値、この2つは生検出のタイムアウト式）。
- `scanForInstruction` の `screenOwnedElsewhere`（main.swift:4060）は `menuScreenActive || systemScreenRecent || phoneScreenRecent || phoneNow || bookScreenRecent` という、上記5つの独立シグナルのその場限りの論理和。この組み合わせ自体がどこにも型として存在しない。

## 3. 消去権限（erase authority）の全数

同一表示に対して独立に「消してよい」と判断できる経路が複数存在する。個々は addendum で正しく直されているが、
権限の数自体は Phase 1 時点でも減っていない。

### 3.1 読む/メニュー/電話/本レーンの正規クリア関数

1. **`clearReadingDisplay(reason:)`**（main.swift:4545）— addendum 75 以降の「正規の」単一リセット関数。
   リセットする: `readingShownFingerprint`, `autoReadShownFingerprint`, `messageCardShownKey`, `messageCardShownResults`,
   `phoneShownKeys`, `phoneShownBounds`, `lastAutoReadFingerprint`。ウィンドウ: `readingPanel`（`readingPanelAutoShown` なら）／
   `readingOverlay`+`bookReader`（`readingOverlayShown` なら）。
   **リセットしない**: `menuShownBounds`, `platedKeys`, `retryCounts`, `lastPhoneContact`, `autoReadShownTexts`,
   `readingMismatchCount`/`autoReadMismatchCount`（呼び出し側が個別にリセット）、指示レーン全体（別権限）。
   呼び出し元: `hideAllOverlays`、`maybeAutoRead` の空ストリーク分岐、`revalidateReadingChips`（screen_changed / 本・電話の種別変化)、`healthTick`（screen_changed_during_stall, ttl）。

2. **`clearPlates(reason:mad:)`**（main.swift:5969）— ピクセル追跡（`PlateTracker`, dead code。`startPlateTracking` は
   main.swift のどこからも呼ばれていない）専用の**第2のリセット関数**。`clearReadingDisplay` とほぼ同じスタンプ集合（`menuShownBounds`
   も含めて）を手で重複定義しており、将来ピクセル追跡が再有効化された場合に両者が独立にずれるリスクをそのまま抱えている。

3. **`hideAllOverlays(reason:)`**（main.swift:2841）— 字幕/マスタートグルOFF時の「全部消す」経路。字幕オーバーレイを直接クリアし、
   `clearReadingDisplay` を条件付きで呼び、**さらにその場で**指示レーンの4変数（`instructionShownText`/`instructionShownResults`/
   `instructionBounds`/`instructionOverlayShown`）を手書きでリセットする——指示レーンの手書きリセットとしては後述3.3の3箇所目。

### 3.2 読む/メニュー/電話レーンの「まだ有効か」判定権限（同一表示に対する独立判定が5つ）

| # | 判定主体 | 周期 | 根拠 |
|---|---|---|---|
| 1 | `revalidateReadingChips`（main.swift:4457） | 指示スキャン周期（約1秒） | `screenKindTracker` による book/phone 短絡、それ以外は `readingShownFingerprint`/`autoReadShownFingerprint` に対する14連続不一致（`fingerprintRetained`） |
| 2 | `maybeAutoRead` 自身の継続判定 | 自動読み取り周期（2〜2.5秒） | `autoReadShownTexts` に対する jaccard/containment（#1とは別アルゴリズム・別状態） |
| 3 | `reconcilePhone` / `reconcileMenu` / `addPlates` のドリフト判定 | 同上 | `phoneShownBounds`/`menuShownBounds` に対する0.012/0.02許容差の座標比較 |
| 4 | `healthTick` の15秒TTL（main.swift:4682-4717） | 2秒 | `lastReadingValidationAt` ＋ `screenChangedSinceReadingValidation()` |
| 5 | `screenKindTracker.stable` 遷移（book/phone のみ） | デバウンス済み | #1 の短絡元。#2・#3 はこれを一切参照しない |

display-lane-audit の addendum 78/79 が実例を記録している通り、#1〜#3 は**同一フレームに対して異なる結論**を出し得る
（電話プレートで #1 が「変化あり」、#3 が「変化なし」を同時に出した実例がメモリに記録済み）。Phase 2 の核心課題はここにある。

### 3.3 指示レーンの手書きリセット（同じ4〜7変数を独立に書く箇所が4つ）

1. `handleInstructionCandidate` 空候補分岐（main.swift:4104-4125、`immediateClear` または6ミス猶予後）
2. `healthTick` の指示TTL（main.swift:4718-4730、`lastScreenOCRSuccessAt` から15秒）
3. `hideAllOverlays`（上記3.1-3）
4. `stopInput`（main.swift:1472、入力停止時。こちらは `readingShownFingerprint` 等レーン側のスタンプは触らず、指示レーンのみ全リセット）

いずれも対象変数の集合がテキスト上一致していることを人力で保っているだけで、共有関数は無い。

### 3.4 ウィンドウ可視性のみを変える経路（フラグ非同期のまま）

- `windowDidMiniaturize`（main.swift:2459-2462）— `overlay`/`readingOverlay`/`instructionOverlay` を `orderOut` するのみ。
  `readingOverlayShown` 等は一切触らない（次の表示サイクルで再同期される前提）。
- `applicationWillTerminate` — `overlay.close()` のみ。終了時なので無害。

## 4. ドリフト補正パターンの4重実装（addendum 10/65/68/76）

「内容は一致しているが座標が動いた（カメラパン、持ち手の動き等）ので再描画する」判定が、**4箇所で独立に実装**されている。

| 対象 | 実装 | 許容差 |
|---|---|---|
| 電話プレート | `reconcilePhone` 内インライン比較（addendum 10） | midX/midY 0.012、width 0.02 |
| メニューカバー | `maybeAutoRead` 内インライン比較（addendum 65） | 同上（値は共通だが定数としては非共有） |
| 指示チップ | `refreshedInstructionBlocks`（main.swift:5062、addendum 68） | 同上、共有関数化済み |
| メッセージカード | `handleMessageCard` から `refreshedInstructionBlocks` 呼び出し（addendum 76） | 同上、指示チップと共有 |

後ろ2つは共有関数化されているが、前2つ（電話・メニュー）は同じ閾値を独自にインライン実装している。定数は4箇所とも同じ値だが、
1箇所の変更が残り3箇所に伝播しない。

## 5. 既存の「世代」概念（Phase 2 の土台）

このコードベースには既にジェネレーション方式の雛形が3つ、互いに独立したスコープで存在する。

- `inputGeneration`（main.swift:347、Int）— 入力（capture/file）の開始・停止ごとに加算。古い入力からの遅延コールバックを
  `guard self.inputGeneration == generation` で弾く、最も広く使われている世代。
- `autoReadGeneration`（main.swift:1225、Int）— 自動読み取りのウォッチドッグ/停止時のみ加算。`inputGeneration` とは別スコープ
  （入力は生きたまま自動読み取りだけ世代を進めることがある）。
- `instructionRequestID`（main.swift:1203、UInt64）— 指示チップの**1翻訳要求**単位。ABA競合対策として第4回レビューで導入。

いずれも「このスコープの状態を書き換えてよいのは、開始時に捕まえた世代と現在の世代が一致する完了だけ」という同じ発想だが、
スコープも変数名も実装もレーンごとにばらばらで、読む/メニュー/電話/本チップ・レーン（§1.2）にはこの発想が一切適用されていない
（§1.2の5箇所の書き込み元は、世代チェックではなく `inputGeneration`/`autoReadGeneration` の既存ガードに相乗りしているのみで、
「このスタンプを書いた時点の表示世代」という概念自体を持たない）。

## 6. Phase 2: DisplayCoordinator 設計（設計のみ、コード未適用）

### 6.1 目的

§3 で洗い出した「同じ表示に対する独立した消去/有効性判定の集合」を、表示スロットごとに**単一の権威**へ集約する。
個別のバグ修正ではなく、addendum 68/75/76/78/79 が繰り返し手で合わせてきた不変条件（「このスタンプ集合は常に一緒にリセットされる」
「このドリフト判定は全レーンで同じ基準を使う」）を型として強制できる形にする。

### 6.2 スロットの単位

ウィンドウ単位ではなく、§1 で洗い出した「独立した表示内容」単位でスロットを切る（ウィンドウは複数モードを共用しているため、
ウィンドウ単位では粒度が粗すぎる）。

```
enum DisplaySlot {
    case subtitle
    case instructionChip
    case readingContent(ReadingContentKind)   // .gameplayChips / .phonePlates / .menuCover / .messageCard / .book
}
```

`readingContent` を4+1のケースに分けるのは、§3.2 の「電話/メニュー/メッセージカード/本それぞれが独立にドリフト判定・有効性判定を
持っている」事実をそのまま型にするため。スロット自体は依然として「読む系レーン全体で1個のウィンドウ資源（`readingOverlay` or
`bookReader`）を奪い合う」という事実（排他性）も表現する必要があるので、スロットの集合とは別に「このティックで `readingOverlay` を
占有しているのはどのスロットか」を持つ。

### 6.3 世代番号

```
struct DisplayGeneration: Equatable { private var value: UInt64 }
```

§5 の3つの既存ジェネレーション（`inputGeneration`/`autoReadGeneration`/`instructionRequestID`）を置き換えるのではなく、
**スロットごとに1本**持たせる形に一般化する。スロットの内容を書き換える（表示する／クリアする／ドリフト再配置する）操作は必ず
世代を1進め、非同期の翻訳タスクは開始時に捕まえた世代を完了時に比較する。`inputGeneration` が変わった（入力そのものが別物になった）
場合は全スロットの世代を一括で進める一段上の操作として扱う（既存の `inputGeneration` 自体はそのまま残す——入力ライフサイクルという
別の軸であり、表示スロットのジェネレーションに統合する対象ではない）。

### 6.4 スロット状態

```
struct DisplaySlotState {
    var generation: DisplayGeneration
    var fingerprint: String              // §1.2 の3種類のフィンガープリントを1本に統一
    var shownAt: Date?                   // lastReadingValidationAt 相当、スロットごとに持つ
    var validatedSignature: [UInt8]      // readingValidatedSignature 相当
    var bounds: [String: CGRect]         // phoneShownBounds/menuShownBounds/instructionShownResults 相当の統一表現
    var isVisible: Bool
}
```

`readingShownFingerprint`/`autoReadShownFingerprint`/`lastAutoReadFingerprint`/`autoReadShownTexts` という4本の並存
（§1.2）は、スロットが分離される（`.menuCover` のフィンガープリントと `.phonePlates` のフィンガープリントは別のスロット状態に
属する）ことで自然に1本へ収束する——同じスロットに対して複数アルゴリズムで同じ問いを独立に聞く理由が無くなる。

### 6.5 唯一のクリア入口

```
coordinator.clear(_ slot: DisplaySlot, reason: String)
```

§3.1〜3.3 の `clearReadingDisplay`/`clearPlates`/`hideAllOverlays` 内の指示レーン手書きリセット/`handleInstructionCandidate`
の空候補分岐/`healthTick` の2つのTTL分岐/`stopInput` の指示レーンリセットは、すべてこの1関数呼び出しに置き換わる対象。
「どのスタンプを一緒にリセットするか」はスロットの `DisplaySlotState` の定義にのみ存在し、呼び出し側が列挙する必要が無くなる
（addendum 31/61/75/76 が繰り返し踏んだ「このスタンプのリセットが漏れていた」という失敗クラス自体を構造的に排除する）。

### 6.6 唯一の有効性判定入口

```
coordinator.isStillValid(_ slot: DisplaySlot, against current: ScreenSnapshot) -> Bool
```

§3.2 で列挙した5つの独立判定（`revalidateReadingChips`／`maybeAutoRead`の継続判定／`reconcilePhone`/`reconcileMenu`の
ドリフト判定／`healthTick`のTTL／`screenKindTracker`）は、それぞれ「どの判定基準を使うか」が異なるため関数自体を1つに
潰すことはしない（book/phone はデバウンス済み種別一致、menu/message-card は座標ドリフト、汎用レーンは指紋の14ミス）。
代わりに、これらを `DisplaySlot` ごとの**戦略**として `DisplayCoordinator` に登録し、呼び出し側（`revalidateReadingChips`等の
スキャンループ）は「このスロットは今も有効か」だけを聞く形に統一する。同一フレーム内で #1〜#3 が異なる結論を出すこと自体は
（スロットが分離されていれば）起こり得なくなる——異なる結論を出していたのは、本来別スロットの状態を同じ `readingShownFingerprint`
的なグローバル変数越しに見ていたから、というのが§3.2の実例（phone）の根本である。

### 6.7 ドリフト補正の一本化

§4 の4実装を `coordinator.driftCorrect(_ slot: DisplaySlot, candidates:) -> (bounds: [...], drifted: Bool)` に統一し、
許容差定数（0.012/0.02）をスロット共通の1箇所に定義する。`refreshedInstructionBlocks`（main.swift:5062）が実質的な
叩き台になる——指示チップとメッセージカードは既にこれを共有しているので、電話・メニューを同じ関数に載せ替えるだけで4実装が1つになる。

### 6.8 ウィンドウ占有の明示化

`readingOverlay` が4モードを共用している事実（§0）をコーディネータ側で型にする:

```
coordinator.currentOwner(of window: OverlayWindowRef) -> DisplaySlot?
```

`presentReading`/`handleMessageCard`/`showPhone`/`addPlates` 等が `readingOverlay.show(...)`/`showPlates(...)` を
呼ぶ前に、このコーディネータへ「このティック、このウィンドウを使うのは私だ」と申告する形にすることで、呼び出し側の規律だけに
依存している現状の排他性をコーディネータが保証する形に変える。

### 6.9 非対象・Phase 2 の範囲外

- `screenKindTracker`／`menuScreenActive`／`systemScreenRecent`／`phoneScreenRecent`／`bookScreenRecent`（§2）の統合は
  本設計の対象に含めない——これらは「表示の消去権限」ではなく「スキャンの入力ゲート」であり、別の棚卸しが要る。
  `DisplayCoordinator` の有効性判定戦略（§6.6）が参照する**入力**としてのみ扱う。
- `autoReadMismatchCount`（死んだ変数、§1.2末尾）のような個別の不要コードの削除は、個別修正にあたるため本棚卸しでは行わない。

## 7. 「地元の安全」衝突の切り分け（2026-12-27 22:35、id359/361）

正確さレーンが「id359・361で`Local: ...`が無関係な『地元の安全』を返すキャッシュ衝突が再発（通算5・6回目）」と報告した件を
`session-5D64C603-4E33-457D-81E0-74314B8A8577.jsonl`（診断ログ本体、`~/Library/Application Support/GTAOverlay/diagnostics/`）
から実イベントを引いて切り分けた。結論: **表示側のキャッシュ衝突ではない**。字幕レーン（`detected`/`translation_started`/`displayed`、
main.swift:1894以降）だけで起きている、`Plamo`翻訳そのものの系統的誤訳で、このセッション全体を通じて6件とも下表の通り同一パターン。

| id | at (UTC) | 原文冒頭 | 行数 | 表示訳 | `subtitle_translation_reused`あり? |
|----|----------|----------|------|--------|-------------------------------------|
| 63 | 11:33:55 | `Local: God damn, girl, why you so emotional?...` | 2 | `地元の安全\nあんたの男じゃ満足いかない？` | なし |
| 154 | 11:59:47 | `Local: Take a long walk off a short pier, Satan!` | 1 | `地元の安全` | なし |
| 167 | 12:05:39 | `Local: Ey psycho, you're gonna kill someone!!` | 1 | `地元の安全` | なし |
| 265 | 12:27:00 | `Local: Nice job, moron! You better leave your info!` | 1 | `地元の安全` | なし |
| 359 | 12:44:41 | `Local: Aghh, bitch! Fuck yo' crazy ass...` | 2 | `地元の安全\n警備員：チンポでも食え！` | なし |
| 361 | 12:44:48 | `Local: Bruh, what the fuck? Chill!` | 1 | `地元の安全` | なし |

共通条件:
- 原文の**先頭行が必ず話者ラベル`Local:`で始まる**（GTA汎用市民NPCの話者タグ。固有名ではない）。6/6一致。
- 6件とも`translation_started`はログされるが`subtitle_translation_reused`は一度もログされていない＝`SubtitleTranslationCache`
  （main.swift:7621、テキスト完全一致キー・15分TTL）は**ヒットしていない**。毎回フレッシュな`translator.translate(job.text)`呼び出しの結果。
  原文が63/154/167/265/359/361で全て異なる（話者ラベル以外は違う罵倒文）ため、そもそも同一キーになり得ない。
- 発生間隔は26分・6分・21分・17分・7秒とバラバラで、どの2件も「直前の表示から数秒以内の再利用」という形になっていない
  （一番近い359→361でも7秒）。
- 複数行ブロックでは`Local:`の行だけが`地元の安全`に潰れ、同じブロック内の別話者の行（id63の2行目、id359の`Security Guard:`行）は
  正しく翻訳されている。壊れているのは話者ラベル`Local:`に反応した**その1行の翻訳結果**であって、ブロック全体やキャッシュではない。

**前回検索で拾えなかった理由（検索条件の穴、レーンの取り違えではなくフィルタの粒度）**:
1. 前回（22:15報告）は`reading_block_translated`（読む/メニュー/電話/本チップ・レーンの翻訳イベント、§1.2）を検索した。
   6件とも字幕レーンの`displayed`/`detected`であり、`reading_block_translated`には最初から出現し得ない（前回の「0件」自体は正しい
   が、探す場所が違った）。
2. `displayed`（字幕）側の重複検索は「翻訳文**完全一致**・id相異・**5秒以内**」という条件だった。これは2点とも今回のパターンを
   除外する設計になっている: (a) id359の表示文は2行（`地元の安全\n警備員：...`）でid361の1行（`地元の安全`）と完全一致しないため
   文字列等価では拾えない。(b) 6件中もっとも近い359→361でも間隔7秒で、5秒という閾値はそもそも全ペアを除外する。
   このフィルタは「直前の表示をそのまま再利用した」型の衝突（同一文字列・短時間）を狙ったもので、「話者ラベル単位で毎回フレッシュに
   誤訳される」型のこの不具合とは検出対象が別物だった。

**Phase 2（DisplayCoordinator／世代・スロット設計、§6）がここに効くか**: 効かない。世代番号・スロット設計が守るのは「このスロットを
書いてよいのは、捕まえた世代と現在の世代が一致する完了だけ」という**表示の時点・所有権**の整合性（§5〜§6.3）であり、`translator.translate`
が返す**翻訳内容そのものの正しさ**には関与しない。本件は`job.generation == self.inputGeneration`のチェック（main.swift:1938）を
正常に通過した上で、正しい世代・正しいウィンドウに、誤った翻訳文を正しく表示している。つまり表示経路は仕様通りに動作しており、
DisplayCoordinatorを入れても同じ誤訳が同じように表示される。

**今回入れた修正: なし（コード不変更）**。原因が翻訳モデル（Plamo）の話者ラベル`Local:`に対する系統的誤訳であり、辞書
（`data/fewshot.json`/`reading-terms.json`）にも該当する教師例が見当たらない（`grep`で確認済み、該当なし）ため、表示層でのsource/id
照合による特殊ケース分岐は対症療法になる（指示の禁止事項に抵触）。修正はプロンプト/few-shot側（正確さレーンの担当範囲、かつ
`performance_optimization_pass`メモの標準方針でモデル変更は意図的に凍結中）に属するため、本追補では根拠の記録と切り分けのみ行い、
推測でのコード変更は行わなかった。
- 実装（コード変更）そのものは本ドキュメントの範囲外。Phase 2 はあくまで設計として記録し、適用は別途の合意を要する。
