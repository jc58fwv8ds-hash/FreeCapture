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

### 3.1 読む/メニュー/電話/本レーンの正規クリア関数（スライス4でcoordinator連携を追加、2026-12-28）

1. **`clearReadingDisplay(reason:)`**（main.swift:4580）— addendum 75 以降の「正規の」単一リセット関数。
   リセットする: `readingShownFingerprint`, `autoReadShownFingerprint`, `messageCardShownKey`, `messageCardShownResults`,
   `phoneShownKeys`, `phoneShownBounds`, `lastAutoReadFingerprint`。ウィンドウ: `readingPanel`（`readingPanelAutoShown` なら）／
   `readingOverlay`+`bookReader`（`readingOverlayShown` なら）。
   **リセットしない**: `menuShownBounds`, `platedKeys`, `retryCounts`, `lastPhoneContact`, `autoReadShownTexts`,
   `readingMismatchCount`/`autoReadMismatchCount`（呼び出し側が個別にリセット）、指示レーン全体（別権限）。
   呼び出し元: `hideAllOverlays`、`maybeAutoRead` の空ストリーク分岐、`revalidateReadingChips`（screen_changed / 本・電話の種別変化)、`healthTick`（screen_changed_during_stall, ttl）。
   スライス4着手前にこの8呼び出し元すべてを再点検（スライス3が指示レーンで行ったのと同型の確認）——
   全箇所が手書きの重複リセットなしでこの関数を直接呼ぶだけで、addendum 75の「単一正規関数」という主張は
   そのまま現行コードでも成立していた（指示レーンのような食い違いは見つからず）。
   **スライス4で追加**: 関数の最後で `displayCoordinator.clear(.readingContent(kind), reason:)` を
   `gameplayChips`/`phonePlates`/`messageCard`/`book` の4スロットに対して無条件に呼ぶ（スタンプのどれが実際に
   アクティブだったかに関わらず、指示レーンの`clearInstructionLane`と同じ「無条件・冪等」方式）。`menuCover`は
   意図的に対象外——この関数は`menuShownBounds`を一度も触らないため、そのスロットをクリアするのは実際に
   無い効果を主張することになる。`DisplayCoordinator.isStillValid`はまだno-op（スライス7まで）なので、この
   追加は内部の世代カウンタ以外のどこからも読まれておらず、挙動への影響はゼロ（純粋な配管の前倒し）。

2. **`clearPlates(reason:mad:)`**（main.swift:5977）— ピクセル追跡（`PlateTracker`, dead code。`startPlateTracking` は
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

### 3.3 指示レーンの手書きリセット（スライス3で統合済み、2026-12-28）

**訂正（2026-12-28）**: 本節は当初「4箇所の変数集合はテキスト上一致している」と記していたが誤りだった。スライス3着手前の再点検で、
実際には4箇所とも対象変数の集合が食い違っていたことが file:line 付きで確定した（詳細下記）。「人力で一致を保っているだけ」という
診断自体は正しかったが、「実際に一致している」という結論は誤りだった。

1. `handleInstructionCandidate` 空候補分岐（旧main.swift:4104-4125、`immediateClear` または6ミス猶予後）
2. `healthTick` の指示TTL（旧main.swift:4718-4730、`lastScreenOCRSuccessAt` から15秒）
3. `hideAllOverlays`（上記3.1-3）
4. `stopInput`（旧main.swift:1472、入力停止時。こちらは `readingShownFingerprint` 等レーン側のスタンプは触らず、指示レーンのみ全リセット）

**食い違いの実態（統合前）**:
- (1) `stopInput` だけ `instructionBounds` をリセットしていなかった。`beginInput` もこの変数を触らないため、古い入力の
  チップ座標が次の入力に phantom な回避領域として持ち越され得た（`instructionBounds` は字幕プレート・電話/メニューのプレート
  レイアウト・読むオーバーレイの obstacle 回避の4箇所から読まれる — §1.3、main.swift内 grep で確認）。
- (2) `healthTick` の指示TTLと `hideAllOverlays` はどちらも `instructionTask` をキャンセルしていなかった。`healthTick` 側は
  `instructionRequestID`/`instructionCandidateText` を同時にリセットしていたため、タスク完了時のガード
  （`requestID == self.instructionRequestID && promptMatches(text, self.instructionCandidateText)`、main.swift:4213-4216相当）
  で結果的に無効化されていた（表示には影響しないが、無駄な翻訳が最後まで走っていた）。
- (3) `hideAllOverlays` は `instructionOverlayShown` が true の場合にしか何もせず、「翻訳中だがまだチップは出ていない」状態
  （`instructionTranslatingText` が非空、`instructionOverlayShown` は false）では `instructionCandidateText`／
  `instructionMissCount`／`instructionRequestID`／`instructionTranslatingText` のいずれも触らなかった。この場合、上記ガードの
  両条件（requestID一致・candidateText一致）がどちらも変化しないまま残るため、オーバーレイOFF操作の後でも進行中の翻訳タスクが
  完了時にガードを通過し、チップを再表示し得る——コード上たどれる再現パスとして確定（実画面は未確認）。

**統合内容（スライス3、コミット時点）**: 4箇所すべてが `AppDelegate.clearInstructionLane(reason:)` を呼ぶ形に置き換わった。
この関数が指示レーンの全スタンプ（`instructionOverlayShown`/`instructionShownText`/`instructionShownResults`/`instructionBounds`/
`instructionCandidateText`/`instructionMissCount`/`instructionRequestID`/`instructionTask`/`instructionTranslatingText`）を
一括でリセットし、`DisplayCoordinator.clear(.instructionChip, reason:)` も合わせて呼んで世代カウンタを進める。各箇所固有の
ログイベント名（`instruction_cleared`/`instruction_ttl_cleared`）とTTL/猶予回数の条件分岐自体は変更していない
（`clearInstructionLane` 自体はログを出さない）。挙動差分は上記(1)(2)(3)の3点のみ。回帰テストは
`Tests/GTAOverlayTests/ReadingCleanupTests.swift` の `testDisplayCoreSlice3ClearInstructionLaneResetsAllStamps`/
`...IsIdempotentWhenNothingActive` と `Tests/GTAOverlayTests/DisplayCoordinatorTests.swift`。実画面での「OFF後再表示」の
再現/非再現は未確認。

### 3.4 ウィンドウ可視性のみを変える経路（フラグ非同期のまま）

- `windowDidMiniaturize`（main.swift:2503-2521、旧2459-2462）— `overlay`/`readingOverlay`/`instructionOverlay` を
  `orderOut` するのみ。`readingOverlayShown`/`instructionOverlayShown` 等は一切触らない。
  **訂正（2026-12-28 10:5x、§9.1指示レーン棚卸しで確定）**: 本節は当初「次の表示サイクルで再同期される前提」と
  記していたが、この前提は指示レーンに関しては成立しない。再同期を担うはずの`alignOverlay`は
  `!preview.isMiniaturized`をガードの先頭に置いており（main.swift:7571）、ミニマイズ中は
  `OverlaySuppression.suppressed`を`true`にする行（7580）に到達しない——つまりミニマイズは
  「窓を隠す」ことはしても「再表示をブロックする」ことをしていない。`scanForInstruction`はミニマイズを
  見ないまま動き続けるため、ミニマイズ中に新規候補が来ると`instructionOverlay.show()`が
  `OverlaySuppression.suppressed==false`のまま`orderFrontRegardless()`を呼び、チップが浮遊表示され得る
  （詳細・診断ログ追加は§9.1 2026-12-28 10:5x節）。`readingOverlay`/`overlay`（字幕）も同じ
  `OverlaySuppression`を共有するため、同型のリスクを持つ可能性があるが、今回は指示レーンのみ確認した。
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

## 8. Phase 2 実装スライス分解（2026-12-27 23:05、2026-12-28 スライス5・7適用済み、スライス6は着手見送り）

§6 の設計を、1コミットずつ安全に入れられる8スライスに分解する。スライス1・2（型定義／coordinatorの器、2026-12-28
時点でHEAD d5c81db）、スライス3（指示レーンのクリア統合）、スライス4（読む/メニュー/電話/本レーンの
`clearReadingDisplay`へのcoordinator連携追加）、スライス5（`clearPlates`統合、本追補）まで適用済み。スライス6以降は未着手。

### 8.0 分解方針

- 最初の2スライスは**純粋な追加のみ**（既存コードのどこからも参照しない新規型）にして、Phase 1 の棚卸し自体に
  書き間違いが無かったかを型を書く過程で再確認する安全弁にする。
- 実配線は**指示レーンから**始める（§6.5のクリア統合のみ、§6.6の有効性判定には触れない）。理由: §1.3で3状態＋
  4〜7変数が既に1箇所に列挙済みで、§3.3で「4箇所の手書きリセットが同じ変数集合」であることも文書化済みなので、
  移行前後の等価性を新規テスト1本で機械的に検証できる（addendum 75 がクリア統合で使ったのと同じ型のテスト）。
  読む/メニュー/電話/本レーン（§1.2）はスタンプが7種類・書き込み経路が5つあり指示レーンより大きいので後回し。
- ドリフト補正の一本化（§6.7）と有効性判定の戦略化（§6.6）は、**実際に表示挙動が変わり得る**（経路は変わるが
  閾値や結論は変わらないはず、という前提の書き換え）ため、クリア統合（事実上ノーオペの配管替え）より後に置く。
- 有効性判定（§6.6）の5独立判定の統合は最もリスクが高い（§3.2の「同一フレームで異なる結論」を正す本丸そのもの）
  ので最後。最初は**置き換えず並走**させてログ比較するだけに留める案をスライス7に入れる。

### スライス一覧

| # | 内容 | 触る関数/型 | 行数見積 | 検証方法 |
|---|---|---|---|---|
| 1 | `DisplaySlot`/`DisplayGeneration`/`DisplaySlotState` を新規追加（§6.2〜6.4の型定義そのまま）。既存コードのどこからも参照しない | 新規型のみ、既存関数は無変更 | +40〜60 | `swift build`のみ（参照元が無いので動作に影響しようがない）。`swift test`全件が現状のまま通ることの確認（回帰ゼロの確認） |
| 2 | `DisplayCoordinator`の器を追加。`clear(_:reason:)`/`isStillValid(_:against:)`のシグネチャだけ用意し、中身は未実装(`fatalError`等ではなくno-op)。AppDelegateにプロパティとして持たせるが、どのメソッドからも呼ばない | 新規型のみ | +50〜80 | 同上。配線が無いので挙動に触れない |
| 3 | **適用済み（2026-12-28）**。指示レーン（§3.3の4箇所）のクリアを`AppDelegate.clearInstructionLane(reason:)`経由（内部で`displayCoordinator.clear(.instructionChip, reason:)`も呼ぶ）に置き換え。当初案の「`DisplayCoordinator`が指示4〜7変数そのものを持つ」形ではなく、変数はAppDelegate側に残したまま単一リセット関数に集約する形になった（coordinatorはAppDelegateの参照を持たないため、変数そのものの移動は後続スライスの範囲） | `handleInstructionCandidate`空候補分岐、`healthTick`指示TTL、`hideAllOverlays`、`stopInput` の4箇所＋新規`AppDelegate.clearInstructionLane`＋`DisplayCoordinator.clear`実装 | 実績: 4箇所の手書き部分を関数呼び出しに置換、`clearInstructionLane`本体+約20行、`DisplayCoordinator.clear`実装+約10行 | 新規回帰テスト`testDisplayCoreSlice3ClearInstructionLaneResetsAllStamps`/`...IsIdempotentWhenNothingActive`（ReadingCleanupTests.swift）＋`DisplayCoordinatorTests.swift`（世代カウンタ・スロット独立性）。`swift build`／`swift test`全件（127実行/19 skip/0 failure）確認済み。実画面は未確認（「直した」とは言わない） |
| 4 | **適用済み（2026-12-28）**。読む/メニュー/電話/本レーンの正規クリアを統合（`clearReadingDisplay`のみ、`clearPlates`は次に分離） | `clearReadingDisplay`(main.swift:4580) | 実績: 関数末尾に`displayCoordinator.clear`呼び出し4行＋コメント。呼び出し側8箇所は無変更（再点検の結果、全箇所が既に関数を直接呼ぶのみで手書き重複なし、スライス3のような食い違いは無かった） | 新規回帰テスト`testDisplayCoreSlice4ClearReadingDisplayAdvancesCoordinatorSlots`（ReadingCleanupTests.swift、gameplayChips/phonePlates/messageCard/bookの4スロットが世代前進し`menuCover`は不変なことを確認）。`swift build`／`swift test`全件（128実行/19 skip/0 failure）確認済み。実画面は未確認 |
| 5 | **適用済み（2026-12-28）**。`clearPlates`（`PlateTracker`の呼び出し自体はコード上に残るが、唯一の起動経路`startPlateTracking`がmain.swiftのどこからも呼ばれておらず到達不能＝実質dead code、再点検でも呼び出し元ゼロを確認）も同じ経路に統合し、重複実装を解消 | `clearPlates`(main.swift:6012) | 実績: 関数末尾に`displayCoordinator.clear`呼び出し5行＋コメント（`clearReadingDisplay`と異なり`menuShownBounds`も触るため`menuCover`を含む5スロット全て） | `startPlateTracking`の呼び出し元がmain.swift全体に無いことを`grep`で再確認（定義行と自己言及コメントのみ）。到達不能のためdedicatedな新規テストは追加せず、`swift build`／`swift test`全件（134実行/19 skip/0 failure、速度担当側の並走コミットで母数が128→134に増加、本スライス自体は新規テスト非追加）で既存テストの無回帰のみ確認。実画面は未確認 |
| 6 | ドリフト補正の一本化（§6.7）: 電話・メニューのインライン実装を`refreshedInstructionBlocks`系の共有関数に載せ替え | `reconcilePhone`内インライン比較(main.swift:5734-5851付近)、`maybeAutoRead`内インライン比較(メニュー分岐) | 置き換えで正味-20〜-30（共有関数呼び出しに差し替え） | 既存の電話/メニュードリフトテストがあれば流用、無ければ座標を0.012/0.02の境界値で動かす新規テスト。**実画面A/B**が必要（閾値は同じでも実装経路が変わるため、挙動が変わっていないことを目で確認してからのみ「直った」と言える） |

**2026-12-28 差異調査（着手見送り、理由は下記）**: 現行コードを再確認した結果、このスライスは「閾値は同じでも実装経路が変わるだけ」という前提自体が崩れており、挙動を変えずに載せ替えることはできない。

- 共有関数`refreshedInstructionBlocks`（main.swift:5103-5118）は`shown`要素と`candidates`要素を`$0.text == item.source`の**完全一致**で対応付ける（main.swift:5109）。閾値は`0.012/0.012/0.02`固定（main.swift:5110-5112）。
- 対象は実は3箇所ある（docsが1箇所と書いていた`reconcilePhone`内に実際は2つの独立したドリフト判定がある）:
  1. `maybeAutoRead`内メニュー分岐（main.swift:3438-3450）: 閾値0.012/0.012/0.02は一致するが、候補の対応付けは`Self.matchMemoryKey`（main.swift:3440、main.swift:5861-5876でjaccard≥0.6の曖昧一致）。コメント（main.swift:3456-3461）に「メニュー名がスキャン毎にOCRで微妙に揺れるため、電話の曖昧一致を転用した」と明記されている。
  2. `reconcilePhone`内ドリフト判定①（main.swift:5785-5791）: 閾値0.012/0.012/0.02は一致。対応付けは`phoneMemoryKey`→`matchMemoryKey`（main.swift:5786-5787）で同じく曖昧一致。
  3. `reconcilePhone`内ドリフト判定②（main.swift:5807-5818、「既知ブロックのみで新規なし」分岐、addendum 50）: 閾値が`0.03/0.03`・幅チェックなしで共有関数の`0.012/0.012/0.02`と**別物**。コメント（main.swift:5803-5806）によれば、OCR変動でプレートがちらつくのを抑えるため意図的に緩めた値。
- 差異が挙動に効く経路: (a) 曖昧一致→完全一致に変えると、OCRの読み取り揺れで候補が見つからず「ドリフトなし」に誤判定し得る（addendum 60/64が直した不具合の再発条件と同型）。(b) 判定②を0.012系に寄せると閾値が約2.5倍厳しくなり、addendum 50が抑えたちらつきが再発し得る。
- 結論: §6.7/§8が前提としていた「許容差定数0.012/0.02をスロット共通の1箇所に」は判定②の存在と矛盾するため、そのままでは成立しない。**最小の共有関数拡張案**: `refreshedInstructionBlocks`に(1)一致判定を`(String, [Candidate]) -> Candidate?`のクロージャとして差し替え可能にする引数、(2)閾値を`(dx: Double, dy: Double, dw: Double?)`タプルで呼び出し側から渡せる引数、の2つを追加しデフォルトを現行の0.012/0.012/0.02に保つ。これにより3箇所とも曖昧一致版・判定②は0.03/0.03版を明示的に渡して載せ替えでき、挙動を変えずに一本化できる見込みだが、この拡張自体の実装と実画面A/Bはまだ行っていない。
- 本追補ではコード変更は行わず、docsのみ更新した。スライス6は未着手のまま。

**2026-12-28 06:05 再開時の追加調査（引き続き着手見送り）**: 上記の閾値/一致判定の差異に加え、3箇所すべてに共有関数とは別次元の構造的な不一致があることを確認した。

- `refreshedInstructionBlocks`（main.swift:5115-5130）は**リスト変換**: `shown: [(source, translation, bounds)]`を受け取り、`candidates`と対応付けた**新しい`blocks`リスト**（`drifted`も同時に）を返す。呼び出し側はこの`blocks`を次の表示状態としてそのまま使う。
- 一方、3箇所はいずれも**辞書引き+真偽値ゲート**の形: `menuShownBounds`/`phoneShownBounds`という`[String: CGRect]`を`.contains { ... guard let shown = dict[key] else { return false } ... }`で走査し、`drifted`という`Bool`だけを得て、真なら再構築処理（`reconcileMenu`呼び出し、または後続の翻訳/再配置ロジック）に分岐する（main.swift:3450-3461、5797-5803、5819-5829）。返ってきた`blocks`リストに相当するものはどこにも存在せず、使われてもいない。
- この形状差のため、仮に閾値とクロージャだけ注入可能にしても、3箇所とも「存在しない`translation`フィールドにダミー値を詰めてリストを組み立て、関数を呼び、`drifted`だけ取り出して`blocks`は捨てる」という逆に行数が増えるラッパーが要る。スライス6の目的（正味-20〜-30行の重複解消）に反する。
- 結論: 前回追補の「最小拡張案」（クロージャ+閾値タプル）は閾値/一致判定の差異は解消できても、この辞書 vs リストという構造差は解消しない。3箇所のいずれも「挙動不変と言える範囲での最小拡張載せ替え」の対象にならないと判断し、コード変更は行わなかった。載せ替えるなら「辞書ベースの真偽値ゲート」用の別シグネチャ（例: `driftOccurred(shown: [String: CGRect], candidates:, match:, tolerance:) -> Bool`）を新設する方が筋が良いが、これは§6.7で想定していた「1関数への統合」そのものの見直しになるため、次回の設計判断として持ち越す。
| 7 | **適用済み（2026-12-28）**。有効性判定（§6.6）の5判定を`DisplayCoordinator`に**戦略として登録するが、まだ置き換えない**——既存の5判定はそのまま動かし、coordinator側の戦略結果をログだけに出して並走比較する | `revalidateReadingChips`(main.swift:4516、3箇所: 本/電話の`screenKindTracker`短絡＋汎用14ミス指紋判定)、`maybeAutoRead`継続判定(2箇所: 本保持0.15/成長保持0.75・containment0.8)、menu内インラインドリフト(1箇所、addendum65)、`reconcilePhone`ドリフト(2箇所: 0.012/0.02系と0.03系)、`healthTick`TTL(1箇所) の計9呼び出し箇所に1行ずつログ追加。新規`ReadingValidityJudgment`enum（`DisplayCoordinator.swift`）が5判定のうち4つ（`screenKindDebounce`/`fingerprintMissCount`/`continuationOverlap`/`boundsDrift`/`validationTTL`）を型として登録 | 実績: `DisplayCoordinator.swift`に enum+`isStillValid(by:echoing:)`+約30行のコメント、main.swiftの9箇所に1行(または2行)ずつログ追加、計約40行 | 新規回帰テスト`testIsStillValidEchoesVerdictForEveryJudgment`（`DisplayCoordinatorTests.swift`、5判定全てで`echoing: true/false`境界が素通りすることを確認）。`swift build`／`swift test`全件（146実行/19 skip/0 failure）確認済み。実画面は未確認。ログ自体の中身（実際に食い違うフレームが0件か）は本セッションでは未収集——診断ログの事後解析はこのスライスの範囲外（下記注記） |
| 8 | ウィンドウ占有の明示化（§6.8）: `currentOwner(of:)`を追加し、`presentReading`/`handleMessageCard`/`showPhone`/`addPlates`が`readingOverlay`/`instructionOverlay`を使う前に申告する形に変更 | `presentReading`(6042)、`handleMessageCard`(5851)、`showPhone`(5925)、`addPlates`(5625) | +20〜30 | 新規テスト（2つのスロットが同一ティックで同じウィンドウを申告したら片方が検出されることをassert）＋実画面（§7で見つかった「地元の安全」とは別件なので、ここでは二重表示の“所有権”面だけを見る） |

**2026-12-28 06:35 再開時、スライス7適用の詳細**:

§3.2の5判定の現在のfile:line（再点検して確定、旧行番号から移動済み）:

1. `revalidateReadingChips`（main.swift:4516）— 本短絡(4544)/電話短絡(4570の少し後)/汎用14ミス指紋判定(4600, 4620)の3経路。
2. `maybeAutoRead`継続判定 — 本保持jaccard≥0.15（3428付近）／成長保持jaccard≥0.75またはcontainment≥0.8（3441付近）の2経路。
3. `reconcilePhone`/menu内インラインのドリフト判定 — menu(3463、0.012/0.012/0.02)、`reconcilePhone`の2経路(5853、0.012/0.012/0.02と5876、0.03/0.03)。`reconcileMenu`自体(main.swift:5791)はドリフト判定を持たない（新規メッセージの翻訳＋`presentReading`のみ）——doc表の「reconcileMenu」表記はこの関数ではなく menu内インライン判定（上記）を指していたと確定。
4. `healthTick`の15秒TTL（main.swift:4800付近、`reading_ttl_cleared`を出す分岐）。
5. `screenKindTracker.stable`遷移（main.swift:4499で`observe`、4544/4570〜付近で`.book`/`.phone`として参照）。

**登録・ログ追加（4/5件、9呼び出し箇所）**: 上記1〜4の9呼び出し箇所に`DisplayCoordinator.isStillValid(by:echoing:)`（新規、`ReadingValidityJudgment`enumの5ケースのうち`screenKindDebounce`/`fingerprintMissCount`/`continuationOverlap`/`boundsDrift`/`validationTTL`を含む）経由の1行ログ（`display_core_slice7_compare`、フィールド`slot`/`existing`/`coordinator`）を追加。既存の分岐・戻り値・ログイベント名・閾値は一切変更していない——`isStillValid`は呼び出し側が既に計算したbool（`echoing:`引数）をそのまま返すだけで、coordinator自身は5判定が実際に読んでいる指紋・座標・タイムスタンプ状態を一切保持していない（スライス3〜5が統合したのは各レーンの「クリア」だけで「読み取り」側はまだ移していないため——§3.1のスライス4注記のとおり）。したがって今回の「並走比較」は論理的に常に一致する（呼び出し側の値を2回使っているだけ）——これは意図的なスコープ: 今回の目的は「後でcoordinator側に実データを持たせて置き換える」ための名前付き接続点とログ配線を安全に先回りして作ることであり、構造上の不一致を検出する段階はまだ先（coordinatorが独自の指紋/座標を持ってから）。

**見送り（1/5件）**: #5 `screenKindTracker.stable`は、それ単体で「このスロットは今も有効か」という独立した問いに答えていない——#1の本/電話短絡が読む**入力**の一つに過ぎず（#3.2の脚注が既に明記「#2・#3はこれを一切参照しない」）、#5自身に対応する独立のスロット・判定・ログ箇所を作ると実体のない6番目の判定を捏造することになる。`ReadingValidityJudgment.screenKindDebounce`ケースが#1の本/電話短絡（#5を読んだ**結果**）を指す形で代わりに登録しており、#5はこのケースの「入力」として既にログに写っている。独立項目としては見送り、理由をここに記録。

**数字**: 5判定中4件を戦略として型に登録しログ配線（9呼び出し箇所、ログ行は約13行、`DisplayCoordinator.swift`への追加は enum+メソッド+コメントで約35行）、1件（#5）は独立対応付け不可と判断し見送り。新規テスト1件（`testIsStillValidEchoesVerdictForEveryJudgment`、`DisplayCoordinatorTests.swift`）。`swift build`／`swift test`全件（146実行/19 skip/0 failure）確認済み。実画面は未確認——「直った」とは言わない（そもそも挙動は一切変えていない）。ログの実データ（セッションログを集めて実際に食い違いが0件かを確認する作業）は本セッションでは未収集、次回以降の課題として残す。

### 次回すぐ着手できる最初のスライス（#1）の内容

```swift
enum DisplaySlot: Hashable {
    case subtitle
    case instructionChip
    case readingContent(ReadingContentKind)
}

enum ReadingContentKind: Hashable {
    case gameplayChips, phonePlates, menuCover, messageCard, book
}

struct DisplayGeneration: Equatable {
    private var value: UInt64 = 0
    mutating func advance() { value &+= 1 }
}

struct DisplaySlotState {
    var generation: DisplayGeneration = DisplayGeneration()
    var fingerprint: String = ""
    var shownAt: Date?
    var validatedSignature: [UInt8] = []
    var bounds: [String: CGRect] = [:]
    var isVisible: Bool = false
}
```

配置先は未定（新規ファイル`Sources/GTAOverlay/DisplayCoordinator.swift`を推奨——main.swiftは既に巨大で、§1〜4で
洗い出した全状態がこのファイル1本に集中していること自体が今回の棚卸しの動機の一つだったため、Phase 2の新規コードを
同じファイルに追加するのは本末転倒）。既存コードへの参照は一切追加しない。`swift build`が通ることと、既存の
`swift test`がそのまま（108+件、18 skipped）通ることだけを見れば、このスライス単体の安全性は確認できる。

## 9. 残件3件（二重表示・左右重複・PUT BACK未訳）の経路監査と仮説（2026-12-27 23:05、コード未変更）

20:42実画面報告の3件について、既存コードを file:line で辿って仮説を1〜2件に絞った。**いずれも推測でのコード変更は
行っていない**。確定/棄却に必要な観察点を各項目末尾に明記する。

### 9.1 二重表示

**H1（本命）**: `ReadingLabelsView.mirroredChipRects`（ReadingOverlay.swift:196, 360）は**クラス単位の`static var`**で、
`readingOverlay.labelsView`と`instructionOverlay.labelsView`という**別インスタンス2つが同じストレージを共有**している。
addendum 58の意図（ReadingOverlay.swift:59-64のコメント、main.swift:6145-6155）は「指示チップがゲームプレイ中の読む
チップの場所を避ける／その逆」だが、`chipRectsForObstacles()`（ReadingOverlay.swift:65、呼び出しはmain.swift:4010の
1箇所のみ）は「直近にどちらかの`ReadingLabelsView`インスタンスが描画した場所」を返すだけで、**どちらのウィンドウが
描画したかを区別できない**。instructionOverlayが直前に自分のチップを描いた直後にこの値を読むと、readingOverlayの
チップ位置ではなく instructionOverlay 自身の直前の位置が返り、本来avoidすべき相手の位置情報が欠落したまま次の
チップ配置が決まる——レースの向きによって片方向の相互回避が静かに効かなくなる。

**H2（副次、ゲームプレイチップ以外のケース）**: `showPlates(_:)`（ReadingOverlay.swift:70-80、電話/メニュープレート用）
は`mirroredChipRects`を一切書かない——`chipRectsForObstacles()`が参照する値はそもそも`show(blocks:)`（ゲームプレイ
チップ用）だけが書く。つまり電話/メニューのプレートが出ている間、instructionObstacles（main.swift:4010）はプレートの
存在を**構造的に知らない**。プレート表示中に指示チップが出る状況があれば、回避は最初から行われない。

**確定/棄却に必要な観察**: 次回実画面で重複が再現した瞬間、(a) readingOverlayがゲームプレイチップ表示中かプレート
表示中かを見る——チップ表示中ならH1（レースによる相互回避の失敗）、プレート表示中ならH2（回避機構が最初から無い）。
現状の診断ログ（fab77a8でwindow/generationは追加済みだが座標は一切記録されない、§0のインベントリ通り）だけでは
画面上の重なりそのものは確認できないため、この切り分けはログではなく**実画面のスクリーンショット**が必須。

**H1確定・最小修正（2026-12-28 08:1x、コード変更あり、実画面未確認）**: file:lineで確定——
`mirroredChipRects`の書き手は`ReadingLabelsView.draw()`（ReadingOverlay.swift、クラス単位`static var`、全インスタンス
共有）の1箇所のみだが、`readingOverlay`/`instructionOverlay`という**別インスタンス2つ**がそれぞれ独立に`draw()`を
呼ぶ（main.swift:1607/1608でインスタンス化、show(blocks:)経由でneedsDisplay→描画）。読み手は`chipRectsForObstacles()`
→`currentChipRects()`、呼び出しは`scanForInstruction`内main.swift:4071の1箇所のみで、`instructionObstacles`
（instructionOverlayが自分のチップ配置で避けるべき障害物）を組み立てるのに使う。つまり**意図された読み手は
instructionOverlay側だけ**。ところが修正前は両インスタンスの`draw()`が同じ`static var`に書き込んでいたため、
instructionOverlay自身の直近の描画が走った直後は、instructionObstaclesがreadingOverlayのゲームプレイチップ位置
ではなく**instructionOverlay自身の直前の位置**を読み戻す——addendum 58が意図した「指示チップが読むチップを避ける」
方向が、instructionOverlay側の描画頻度がreadingOverlay側より高い限り実効を失う。直近コミット（474b096、OCRポーリング
250ms→150ms）はinstructionOverlay側（scanForInstruction）の描画頻度をさらに上げており、この静かな無効化がより
頻繁に起こる方向の変更だった。H2（showPlatesがmirroredChipRectsを一切書かない）は現行コードでも再確認済み、変更なし
（この修正はH1のみを対象とし、H2の「プレート表示中は回避機構が構造的に無い」という既存ギャップは意図的に手を
付けていない）。

修正: `ReadingLabelsView`に`var isReadingLane = true`を追加し、`draw()`内の`mirroredChipRects`書き込みと3箇所の
`clearChipRects()`呼び出し、および`ReadingOverlayWindow.orderOut()`の`clearChipRects()`呼び出しを
`if isReadingLane { ... }`でガード。`ReadingOverlayWindow.init(over:tracksChipObstacles:)`に新パラメータ
（デフォルト`true`、既存呼び出し全て無変更）を追加し、main.swift:1608の`instructionOverlay`生成だけ
`tracksChipObstacles: false`を渡す。これでinstructionOverlay側の`draw()`/`orderOut()`は共有staticに一切触れなく
なり、唯一の書き手はreadingOverlayに固定される——描画順序・座標系・既存の避け合いの意図（レーン間の相互参照）は
変更していない。

境界テスト2件を追加（Tests/GTAOverlayTests/ReadingCleanupTests.swift、addendum 75の`AppDelegate()`直接
インスタンス化パターンに倣い、`ReadingOverlayWindow`を直接生成——`cacheDisplay`/`snapshotImage()`経由で`draw()`を
同期的に強制実行できることを確認済み。既存のPanelBurnInRenderTests等は同じ手法をGTA_BURN_PNG環境変数でスキップ
ゲートしているが、今回はアサーションのみで画像出力は不要なためスキップなしで常時実行）:
`testInstructionLaneDrawDoesNotOverwriteReadingLaneChipRects`（instructionOverlayがreadingOverlayの後に描画しても
`chipRectsForObstacles()`が変化しないこと）と`testInstructionLaneOrderOutDoesNotClearReadingLaneChipRects`
（instructionOverlay.orderOut()がreadingOverlay側の値をクリアしないが、readingOverlay自身のorderOut()は従来通り
クリアすること）。修正前のコードに対して両テストが実際に失敗することを一時的な変更で確認済み（1件目:
instructionの座標が返る、2件目: 空配列になる）。`swift build`クリーン、`swift test`159件実行・19 skipped・
0 failures。**実画面では未確認**——この修正が実際の二重表示を解消するかどうかはプレイ中の目視でのみ判断できる。

**H2確定（showPlatesがmirroredChipRectsを書かない件）、2026-12-28 09:0x、コード変更なし:**
H1修正後のコードで再確認。`showPlates(_:)`（ReadingOverlay.swift:80-90）は`labelsView.plates`をセットして
`needsDisplay`するだけで、`draw()`の`plates`分岐（ReadingOverlay.swift:234-239）に入る——この分岐は
プレートを描いたあと`if isReadingLane { Self.clearChipRects() }`（237行目）を呼ぶ。`readingOverlay`は
`isReadingLane == true`（デフォルト、H1修正でも変更なし）なので、**プレート表示中は`mirroredChipRects`が
書かれないどころか、描画の都度クリアされる**。書き手は`show(blocks:)`経由の`draw()`のitems分岐
（385-389行目）だけで、プレート矩形は一度もこの変数に入らない。`chipRectsForObstacles()`の唯一の呼び出し
（main.swift:4076、`scanForInstruction`内）はこの値をそのまま`instructionObstacles`に使うため、
プレート表示中に指示チップが出ればプレートの位置を一切避けない——ドキュメントの既存記述通り、構造的な
欠落として確定。

**実害は確認できず、構造的に到達不能と判断（file:lineで裏付け、ログは未参照）:**
`showPlates`の呼び出しは3箇所のみ（main.swift:5801 `addPlates`／6257 `presentReading`の電話分岐／
6327 `presentReading`のメニュー分岐）、すべて電話・メニュー・設定・マップ画面の文脈。これに対し
`scanForInstruction`は毎スキャン`screenOwnedElsewhere = menuScreenActive || systemScreenRecent ||
phoneScreenRecent || phoneNow || bookScreenRecent`（main.swift:4135）を計算し、真なら
`handleInstructionCandidate`へ空配列＋`immediateClear: true`を渡して指示チップを即時クリアする
（main.swift:4136-4138、addendum 78の仕組み）。`lastPhoneScreenAt`/`lastSystemScreenAt`は
`screen.phone`/`screen.system`が真になった**まさにそのスキャン**でスタンプされ（main.swift:3667-3668、
addendum 79がreading-auto scanの確定信号に揃えた経緯）、`menuScreenActiveUntil`も同じメニュー検出の
瞬間に3秒延長される（main.swift:4545-4553）。つまり`showPlates`を呼ぶ条件が成立する瞬間、同じ画面種別の
ラッチが指示チップ側のゲートも同時に真にする——プレートが出ている間、指示チップはこのゲートにより
構造的に描画自体が起こらない。したがって「プレートが指示チップの障害物になっていない」というH2の欠落は
コード上は実在するが、**それが指示チップの誤配置として画面に現れる経路は今回のコード読解の範囲では
見つからなかった**。この結論はログ（診断イベント）を今回読み直して得たものではなく、コードの追跡のみに
基づく——ログでの追加裏付けは次回以降の課題として残る。

**今回は未修正（理由）:** (2)の条件に照らすと、ReadingOverlay.swift単体で完結し
main.swiftの変更は不要（`chipRectsForObstacles()`のシグネチャ・main.swift:4076の呼び出しは無変更のまま
プレート矩形を返せる）という点は満たせる。しかし確認した通り指示チップはプレート表示中に構造的に描画
されないため、この書き込みを足しても**現状の挙動を一切変えない**（境界テストを書いても「変わらないこと」
しか示せない）。一方で将来`screenOwnedElsewhere`のゲートを緩める判断（指示チップとプレートの共存を許す
方向の仕様変更）が入れば、このmirroredChipRects配線は意味を持つようになる——だがその判断自体は
このゲートを所有するmain.swift側の仕様判断であり、表示担当がReadingOverlay.swift単独で先取りして
良いかは割れる（今は死んでいる経路に配線だけ足す保守コストと、将来の手戻りを避ける利点のどちらを取るか）。
よって実装せず、次回main.swift側でこのゲートを変更する判断が出た場合の最小差分案だけ残す。

**次回main.swift編集時の最小差分案（ReadingOverlay.swift側、未実装）:** `draw()`の`plates`分岐
（234-239行目）で`Self.clearChipRects()`を呼ぶ代わりに、`isReadingLane`のときだけ
`Self.mirroredChipRects = plates.map { $0.rect }`のように書き込む（ロックは既存の`chipRectsLock`を再利用）。
`items`が空に戻った別の分岐（240-243行目、プレートもチップも無い状態）は従来通りクリアのままでよい。
この変更だけなら`chipRectsForObstacles()`の返り値がプレート表示中は空配列からプレート矩形の配列に変わる
だけで、呼び出し側main.swift:4076は無修正のまま新しい障害物を受け取れる。ただし上記の通り、これを
「有効化」として意味あるものにするには、main.swift側で`screenOwnedElsewhere`がプレート表示中の指示チップ
描画を許すように仕様変更される必要があり、それをしない限りこの配線は死んだままなので、単独でやる価値が
あるかは次回main.swift担当と要相談。

**H2「実害なし」結論のログ裏付けパス（2026-12-28 09:3x、コード未変更、main.swift非接触）:**
上のH2確定（09:0x）は「コードの追跡のみに基づく」と自ら明記していたため、今回は既存診断ログ
（`~/Library/Application Support/GTAOverlay/diagnostics/session-*.jsonl`、スイープ上限で保持されている
直近20セッション、2026-12-26 12:xx〜2026-12-27 12:xx台、計約13万行）を読み直して裏付けを取った。

*集計できた数字:* `instruction_displayed` 1872件、`instruction_cleared`（`handleInstructionCandidate`の
空候補分岐、main.swift:4220-4223のみが出すログ）844件。プレート表示相当のイベント
（`reading_layout`の`kind:"phone_plates"`132件＋`kind:"menu_cover"`76件＋`addPlates`の`reading_plates_added`
5件、main.swift:5801/6257/6327由来）計213件。`instruction_displayed`から直後の`instruction_cleared`までを
セッション内で時系列ペアリングできたのは844組（表示のたびに毎回ペアが解決するとは限らない——同じ
プロンプトがclearを経ずに再表示/redrift更新される場合はペア化されず対象外、よって1872件中残り1028件は
今回の集計の範囲外）。このペアの表示→clear間隔は最小0.0秒、中央値3.0秒、平均3.51秒、**最大42.0秒**。

*反例（プレートと指示チップの時間的重なり）が見つかった:* 844組のうち、**22組**で、clearが実際に発生する
前に`reading_layout`（`phone_plates`/`menu_cover`）が最低1回ログされていた——つまりアプリ自身の状態が
「指示チップはまだ表示中」と記録している間にプレートの再描画が起きている。さらに844組のうち43組は、
`screenOwnedElsewhere`由来の`instruction_skipped_menu`/`instruction_skipped_phone`（画面オーナー権ゲートが
真になったことを示すログ、main.swift:4101-4113）が**2回以上**ログされてからようやくclearが発生していた——
addendum 78の`immediateClear`はゲートが真になった**最初のスキャン**で即座にクリアする設計（main.swift:
4212「`if immediateClear || instructionMissCount >= 6`」、missCountを待たずに発火するはず）だが、ログ上は
そう動いていない回がある。

*実例1（session-CF4799BC、03:42:37〜03:42:49、file:lineはmain.swift側、ログは生ログから直接引用）:*
03:42:37に`instruction_displayed`（"PHOTO STUDIO • SELECT X BACK"）。03:42:40/44/45/46/47/48(×2)/49の
**7回**`instruction_skipped_menu`がログされ（`menuScreenActive`が真＝`screenOwnedElsewhere`が真と読める
ので、理論上は03:42:40の時点でimmediateClearが発火しclearがログされるはず）、しかし`instruction_cleared`
が実際に出るのは**03:42:49**——その間、03:42:46に`reading_layout`(`kind:"menu_cover"`, blocks:4)が
ログされている。つまりアプリの記録上、指示チップは少なくとも03:42:46の時点でまだ「表示中」のまま、
3秒後の03:42:49にようやくclearされた。

*実例2（session-D14651AA、10:37:40〜10:37:51）:* `reading_layout`(`kind:"phone_plates"`)が10:37:30から
断続的に出続けている最中の10:37:40に新規`instruction_displayed`（"It's GIVE BACK DAY for Kelly County
SO..."）。以降`instruction_skipped_cluster`（中央密集フィルタ、`screenOwnedElsewhere`とは別ゲート、
main.swift:4131-4140）が11回連続でログされ、その間に`phone_plates`が5回再描画された後、10:37:51に
ようやく`instruction_cleared`（6ミスの猶予期間経由とみられる）。こちらは`screenOwnedElsewhere`ではなく
中央密集フィルタ側の猶予期間が、電話プレートの再描画サイクルより長く効いてしまった例。

*これが意味すること:* H2の「プレートが出ている間、指示チップはこのゲートにより構造的に描画自体が
起こらない」という結論の前提（ゲートが働けば同一スキャンで即時クリアされる）は、今回読んだログの
範囲では**成立していない回が複数ある**。ただし上記はいずれも「H1（mirroredChipRectsの相互回避）」とも
「H2（showPlatesがmirroredChipRectsを書かない件）」とも別の経路——`screenOwnedElsewhere`/
`instructionMissCount`/`clearInstructionLane`の呼び出しタイミングという、main.swiftの指示チップ・ゲート
ロジックそのものの話であり、ReadingOverlay.swiftには一切コードが無い（`menuScreenActive`は main.swift:
4483、`instructionMissCount`の扱いは main.swift:4193-4224、いずれもReadingOverlay.swiftの管轄外）。
よって**ReadingOverlay.swift単体で完結する修正は不可能**——今回は実装せず、main.swift変更が要る
ことだけを確定させ、最小差分案を下に残す。

*今回のトレースで原因を特定しきれなかった点:* コードを読む限り`immediateClear`は`instructionMissCount`の
猶予を待たずに最初のゲート真判定で発火するはずで、なぜ実例1で7回のゲート真判定を跨いでclearが
遅延したのかは、既存のログだけでは判別できない。`clearInstructionLane`の呼び出し元4箇所のうち
`handleInstructionCandidate`の空候補分岐（main.swift:4220）だけが`instruction_cleared`を出し、
`stopInput`（main.swift:1520）と`hideAllOverlays`（main.swift:2901）は区別可能なログを一切出さない
（`healthTick`のTTL経由、main.swift:4867は`instruction_ttl_cleared`を出すが、今回の20セッションでは
0件——TTLがこの遅延の原因である可能性は除外できる）。したがって「表示中のはずのチップが実際には
別経路で既にクリアされていたが、その経路がログに出ない」可能性も否定はできないが、`stopInput`/
`hideAllOverlays`はユーザー操作やセッション終了契機であり、実例1のような数秒〜十数秒間隔での
頻発を説明できるものではない。

*数えられなかった項目（0件ではなく「ログに該当フィールドが無い」）:*
- **座標/矩形の重なり**: `instruction_displayed`・`reading_layout`・`reading_plates_added`のいずれも
  bounds/rectフィールドを持たない（fab77a8で`instruction_displayed`/`reading_overlay_displayed`に
  追加されたのは`window`/`generation`のみ）。このため上記22件は「アプリの状態が両方"表示中"と
  記録していた」ことの確認であり、画面上で実際にチップとプレートのピクセル矩形が重なったかどうかは
  **今回のログ形式では判定不能**。
- **`mirroredChipRects`の相互回避が効かなかった件数**: H1/H2が扱う`mirroredChipRects`自体の値は
  診断ログのどこにも出力されていない（今回grepで再確認、0件ではなく非計装）。02db9b0のH1修正が
  実際に効いたかどうかも、このログ形式のままでは今後も計測できない。
- **`stopInput`/`hideAllOverlays`経由のクリア件数**: 上記の通りログ非出力のため、これらの経路が
  今回の22件や43件にどれだけ寄与したかは不明（0と断定しない）。

*次回main.swift編集時の最小差分案（診断ログの追加のみ、挙動変更なし、未実装）:*
main.swift:4102-4104の`instruction_skipped_menu`と4112-4113/4127-4129の`instruction_skipped_phone`の
`fields`に`"chip_shown": self.instructionOverlayShown`と`"miss_count": self.instructionMissCount`を
追加する。これだけで、次にこの遅延が再現した際、ゲート真判定のその瞬間に「アプリ自身は表示中だと
思っているか」「ミスカウントがいくつか」が直接ログに残り、今回のような前後の状態推測に頼らず原因を
特定できる。挙動は変えないので境界テストは「ログフィールドが増えること」の確認のみで足りるはずだが、
このフィールド追加自体がmain.swiftの変更であり、表示担当の今回のファイル所有範囲外のため実装しない。

`swift build`クリーン、`swift test`実行——件数は本addendum末尾のコミット記録を参照。ドキュメントのみの
変更で、ReadingOverlay.swift・main.swift・辞書・fewshotはいずれも未変更。**実画面は今回未確認**——
上記はすべて過去ログの読み直しであり、現在のビルドで実際にチップとプレートが画面上で重なって見える
かどうかはプレイ中の目視でのみ判断できる。

**2026-12-28 10:0x 再開（main.swift編集権あり、今回のみ）:** 上記の診断追加3箇所
（main.swift、現行行番号は4101/4111/4126付近）を実装した。挙動変更なし（既存fieldsに2件追加しただけ）。
あわせて、未確定のまま次に残す候補原因をもう1つ記録する——`noteScreenScanForMenu`
（main.swift:4536-4556）の`menuScreenActive`は「直前の密集スキャンと今回のフィンガープリントが
一致した場合のみ」3秒延長され、一致しなければ`menuScreenActiveUntil = .distantPast`に即リセットされる
（main.swift:4549-4554）。メニューのカーソル移動やリスト描画のゆらぎで1スキャンでもフィンガープリントが
ずれると、その1ティックだけ`menuScreenActive`が偽に戻り、`screenOwnedElsewhere`（main.swift:4141）も
偽になって`immediateClear`の速い経路が外れ、6ミスの猶予カウンタ側にフォールバックする——addendum 22の
コメント（main.swift:4097-4100「the timed gate alone flickered off between scans」）がまさにこの
仕組みを指しており、22で追加された`systemScreenRecent`の代替ラッチは`menuScreenActive`単体のこの
フラッピングまでは塞がない。ただしこの仮説は実例1（session-CF4799BC、7回連続で
`instruction_skipped_menu`が途切れず出ている＝ゲートが真であり続けたように見える）とは単純には
整合しない——7回ともゲートが真だったなら、上記のフラッピング理論は少なくともそのまま当てはまらない。
今回追加した`chip_shown`/`miss_count`フィールドで次回この遅延が再現すれば、`miss_count`が単調増加なのか
（真の6ミス猶予経由）途中でリセットされているのか（clear→再表示のフラップ経由）を直接判別できるはずで、
その結果を見てから上記のフラッピング仮説を確定/棄却する。今回はこの仮説に基づくゲートの緩和は
実装していない——境界テストで裏付けられず、既存のメニュー誤検知防止（addendum 22本来の目的）を
崩す点滅リスクがあるため。単一消去経路（`clearInstructionLane`）、`immediateClear`のミスカウント閾値、
中央密集フィルタ（4131-4140）はいずれも変更していない。
`swift build`クリーン、`swift test` 168 run/19 skipped/0 failures。**実画面は今回未確認。**

**2026-12-28 10:5x 再開: 指示レーン消去経路の全数棚卸し（main.swift編集権あり、今回のみ）**

上記フラッピング仮説が実例1と整合しないまま残っていたため、今回は仮説検証を一旦止め、`clearInstructionLane`
を通らない迂回路の有無を先に確定させた。main.swift内`instructionOverlay`/`instructionOverlayShown`への
全参照をgrepし、消去・可視性変更に関わる経路を全数列挙:

| # | 経路 | file:line | `clearInstructionLane`経由 | 状態の後始末 | 区別可能なログ |
|---|---|---|---|---|---|
| 1 | `clearInstructionLane`本体 | main.swift:4191-4216（旧4174） | 正規本体 | 全スタンプ一括リセット | 今回追加（下記） |
| 2 | `stopInput` | main.swift:1520で呼び出し、1533-1535で`instructionOverlay`自体の`close()`/`nil`化を追加で実行 | ○（1520） | ○（1533-1535は窓オブジェクト自体の解放であり、呼び出し時点で既に`instructionOverlayShown==false`なので二重クリアではなく無害な冪等操作） | 専用イベント無し（今回`instruction_lane_cleared`で解消） |
| 3 | `hideAllOverlays` | main.swift:2908（旧2901） | ○ | ○ | 専用イベント無し（同上） |
| 4 | `handleInstructionCandidate`空候補分岐 | main.swift:4233-4241（旧4226-4237） | ○ | ○ | `instruction_cleared`（`wasShown`時のみ、既存） |
| 5 | `healthTick`のTTL | main.swift:4888（旧4881） | ○ | ○ | `instruction_ttl_cleared`（既存） |
| 6 | `windowDidMiniaturize` | main.swift:2503-2521（旧2503-2506） | **✗（直接`orderOut`のみ）** | **✗（`instructionOverlayShown`等は一切リセットされない）** | 今回`instruction_hidden_miniaturize`を追加（下記） |
| 7 | `alignOverlay`の遮蔽時`orderOut` | main.swift:7584-7586（旧7567-7569） | ✗（意図的・後述） | 意図的に維持（表示フラグはそのまま、`OverlaySuppression.suppressed`が代わりにガードする） | 既存ログ無し（可視性のみの経路のため追加せず） |
| 8 | `alignOverlay`の復帰時`orderFrontRegardless` | main.swift:7612-7615（旧7595-7597） | N/A（再表示側） | `instructionOverlayShown`を読むだけ | N/A |

**#6が唯一の真の迂回路と確定。実害経路（構造確認のみ、ログ未裏付け）:** `OverlaySuppression.suppressed`
（デフォルト`false`、OverlayWindow.swift:12）を`true`にする書き込みは`alignOverlay`内の1箇所のみ
（main.swift:7580、旧7565）で、その手前のガード`guard let preview, let overlay, !preview.isMiniaturized else { return }`
（main.swift:7571、旧7555）が**ミニマイズ中は関数全体を手前で`return`させる**ため、ミニマイズ中は
`OverlaySuppression.suppressed`が一度も`true`にならない。`windowDidMiniaturize`自身もこのフラグを
触らない。一方`scanForInstruction`（main.swift:3905〜）のガード列には`isMiniaturized`の確認が無く、
ミニマイズ中も`source.latestFrame`（アプリ自身のプレビューとは別の外部キャプチャ）を使ったスキャンは
継続する。新規候補や`refreshedInstructionBlocks`のドリフト更新が来ると`instructionOverlay?.show(...)`
（main.swift:4256/4369付近相当）が呼ばれ、`show()`（ReadingOverlay.swift:98-112）は
`OverlaySuppression.suppressed`だけをゲートに`orderFrontRegardless()`を無条件に呼ぶ——つまり
**プレビュー窓をミニマイズした後でも、ミニマイズ中に新しい指示チップ候補が来れば、そのチップが
画面上にフロート表示され得る**（addendum 8が本来防いだはずの「他アプリの上にプレート/チップが浮く」
と同じ症状がミニマイズ経路だけ再現し得る）。これは今回のコード読解のみで確定した構造的経路であり、
**既存診断ログでの裏付け・実画面での再現確認はいずれも未実施**（ミニマイズ操作自体が診断ログに記録
されておらず、過去セッションで実際に踏まれたかどうかは今回判別できない）。副次効果として、
`instructionOverlayShown`が`true`のまま残ることで`screenScanIdleSkip`（main.swift:3309-3313相当）の
アイドル判定が偽のまま維持され、ミニマイズ中もフルレートのスキャンが続く（表示ではなく速度担当の
領域のため、ここでは指摘のみ）。

**今回の対応方針:** #6の`OverlaySuppression`配線自体を直すと`readingOverlay`/`overlay`（字幕）にも
影響する共有状態の挙動変更になり、「挙動を変えずに」の範囲を超えるため**見送り**。代わりに診断ログ
2件のみを追加（いずれも挙動変更なし、ログ追加のみ）:
1. `windowDidMiniaturize`（main.swift:2503）に`instruction_hidden_miniaturize`
   （`chip_shown`/`miss_count`）——ミニマイズ時点で指示チップが表示中だったかを記録し、次回#6の
   実害経路が実際に踏まれているかをログで追跡できるようにした。
2. `clearInstructionLane`本体（main.swift:4191）に`instruction_lane_cleared`
   （`reason`/`chip_shown`/`miss_count`、何かが実際にactiveだった場合のみ）——#2 `stopInput`と#3
   `hideAllOverlays`経由のクリアが専用イベントを持たず区別できない、という前回(09:3x/10:0x)からの
   持ち越し課題を解消。`reason`に渡される文字列（"stop_input"／`hideAllOverlays`の`reason`／
   "instruction_cleared"／"ttl"）がそのままフィールドに残るため、次回このログだけで4箇所のうちどれが
   発火したか判別できる。

両方ともログ追加のみで分岐条件・既存の`reason`文字列・`immediateClear`/ミスカウント閾値は無変更。
境界テストは`testDisplayCoreSlice3ClearInstructionLaneIsIdempotentWhenNothingActive`
（Tests/GTAOverlayTests/ReadingCleanupTests.swift:1198）が「何もactiveでない状態での呼び出しが
ログを増やさない」ことの間接的な裏付けになっている（新規テストは追加していない——ログ出力自体を
アサートする既存のテストハーネスが無く、今回の追加はいずれも既存の`wasShown`/`wasActive`型の
ガード条件を再利用しただけで新しい分岐を持たないため、境界テストで追う対象が実質無い）。

`swift build`クリーン、`swift test` 169 run/19 skipped/0 failures（前回168からの差分1件は環境要因、
本変更によるテスト数増減ではない）。**実画面は今回未実施**——`instruction_hidden_miniaturize`が
実際に発火するか、発火後に浮遊チップが見えるかは次回プレイ中の目視でのみ判断できる。

**未着手のまま残る課題:**
- #6の`OverlaySuppression`配線自体の修正（`windowDidMiniaturize`または`alignOverlay`のどちらかで
  ミニマイズ時に`suppressed = true`を立てる）は挙動変更になるため未実装。次回着手する場合、
  `readingOverlay`/`overlay`（字幕）も同じ`OverlaySuppression`を共有するため、3レーン同時の挙動変更に
  なる点に注意。
- フラッピング仮説（menuScreenActiveのフィンガープリントずれ、10:0x記載）は実例1との不整合が
  未解消のまま。今回追加した2件のログで次回の再現を待つ。
- `instruction_redrifted`（main.swift:4261相当）経由の`show()`呼び出しも#6と同じ
  `OverlaySuppression`ゲートを通るため、同じ実害経路の対象（今回分けて検証していない）。

**2026-12-28 11:0x再開: #6（`windowDidMiniaturize`迂回）の最小修正実装、main.swift編集権あり（今回のみ）**

上記「未着手のまま残る課題」の1件目に着手した。判断の根拠（file:lineで確定）:

- `alignOverlay`の遮蔽時分岐（main.swift:7596-7603、表の#7相当）は`OverlaySuppression.suppressed = true`を
  立てた上で3ウィンドウを`orderOut`するだけで、`instructionOverlayShown`/`instructionBounds`/
  `instructionMissCount`等の指示レーンの状態は一切リセットしない——表示を止めるが状態は維持する設計が
  既にこの関数内に確定済み事例として存在する。
- `clearInstructionLane`（main.swift:4191、表の#1）は逆に状態を全リセットする正規の消去経路だが、
  呼び出し元は「候補が実際に消えた」（空候補分岐・TTL・`stopInput`・`hideAllOverlays`）場合のみで、
  「プレビューが一時的に見えなくなっただけ」のケースには使われていない。
- ミニマイズは「ゲーム画面の内容は変わらず、ただ見えなくなる」という点で`alignOverlay`の遮蔽
  （他アプリに覆われて`occlusionState`が`.visible`を外れる）と同じ性質であり、`clearInstructionLane`が
  対象とする「候補が消えた」ケースとは異なる。よって**`alignOverlay`の遮蔽分岐に揃える**（表示だけ止め、
  状態は維持）のが整合的と判断した。

**実装**: `windowDidMiniaturize`（main.swift:2503）に`OverlaySuppression.suppressed = true`を追加
（`orderOut`呼び出しの直前）。これにより`show()`/`showPlates()`（OverlayWindow.swift:36、
ReadingOverlay.swift:81/100、いずれも`guard !OverlaySuppression.suppressed else { return }`が先頭）は
ミニマイズ中は全て無発火になり、#6で確認した「ミニマイズ中にscanForInstructionが新規候補を拾って
`instructionOverlay?.show()`が無条件に`orderFrontRegardless()`してしまう」経路を構造的に塞いだ。
`clearInstructionLane`は呼んでいない——理由は上記の通り、`alignOverlay`の遮蔽分岐がこのケースで
状態を維持する設計を既に選んでいるのに揃えるため。

**復帰（`windowDidDeminiaturize`）側は無変更で足りる**: 同関数は既に`alignOverlay()`を呼んでおり
（main.swift:2546、旧2524）、`alignOverlay`は`OverlaySuppression.suppressed = !previewVisible`
（main.swift:7619相当、現行の`guard`通過後）を**その時点の実際の`occlusionState`から再計算**し、
`instructionOverlayShown`が真なら`orderFrontRegardless()`で再表示する（main.swift:7644-7647相当）。
つまり復帰後にチップが「戻る」のは意図通り、かつ`alignOverlay`が元々持っていた再計算ロジックに
乗るだけで新しい分岐は増えていない。

**`readingOverlay`／字幕`overlay`への波及は意図通り（分けて確認）**: `OverlaySuppression.suppressed`は
3レーン共有のフラグで、`overlay.show()`（字幕、OverlayWindow.swift:36）・`readingOverlay`の
`show(blocks:)`/`showPlates()`（ReadingOverlay.swift:81/100）も同様にミニマイズ中は無発火になる。これは
`alignOverlay`の遮蔽分岐が元から3レーン同時に止めている設計（main.swift:7599-7601で3ウィンドウとも
`orderOut`、`suppressed`も共有）と完全に同一の挙動であり、新たな波及ではなく**既存の共有設計をもう一つの
契機（ミニマイズ）にも適用しただけ**——「プレビューが見えていない間は3レーンとも描画しない」という
addendum 8の原則がミニマイズにも一貫して効くようになった、という意味で意図通りと判断した。

**境界テスト**: `testShowNoOpsWhileOverlaySuppressed`（Tests/GTAOverlayTests/ReadingCleanupTests.swift、
H1の2テストの直後）を追加。`ReadingOverlayWindow`を直接構築し、`OverlaySuppression.suppressed = true`の
状態で`show(blocks:)`を呼んでも`chipRectsForObstacles()`が空のまま（＝`draw()`の空items分岐がクリアした
だけで実際のチップ内容は一切書き込まれていない）ことを確認し、同じ呼び出しを`suppressed = false`に戻して
再実行すると非空になることで対照を取った（テスト内で`OverlaySuppression.suppressed`の元の値を保存・
`defer`で復元——プロセス共有のstatic varのため他テストを汚染しないよう配慮）。`windowDidMiniaturize`自体は
`preview`/`overlay`の実ウィンドウ生成を要するため、既存テスト群と同じく直接の呼び出しテストは追加して
いない（addendum 75のテスト境界と同じ制約）。

**未確認のまま残る点（はっきり明記）**:
- **実画面でのミニマイズ→復帰の目視確認は今回未実施**。この修正でチップが浮遊しなくなること、
  復帰後に正しい内容のチップが戻ること、いずれも「直った」とは言わず未確認として報告する。
- #6が過去に実際に踏まれたかどうかは、前回追加した`instruction_hidden_miniaturize`ログが
  今回の診断セッション群（最新2026-12-27 22:07、新規プレイデータなし）にまだ記録されていないため
  依然として裏付けなし。
- 復帰直後に表示される内容が、ミニマイズ中に裏で更新された`instructionShownResults`/`instructionBounds`
  （drift更新分岐、main.swift:4286-4294）を反映した**描画されていない**状態のまま`orderFrontRegardless()`
  される可能性がある——`show()`がno-opだった間はラベルビューの`items`も実際には更新されないため、
  復帰直後の一瞬だけ古い見た目のまま前面に出ることがあり得る。これは`alignOverlay`の遮蔽分岐が元々
  抱えている同じ特性（新規ではない）であり、今回はこの特性自体の是非を判断する範囲外として未着手。
- フラッピング仮説（10:0x記載分）・`instruction_redrifted`経由の同ゲート検証（上記「未着手」リスト2/3件目）は
  引き続き未着手。

`swift build`クリーン、`swift test` 171 run/19 skipped/0 failures（前回169からの差分2の内訳：169ベースライン＋
表示担当の本修正が追加した`testShowNoOpsWhileOverlaySuppressed`（Tests/GTAOverlayTests/ReadingCleanupTests.swift:1392、
コミット543fe5b）1件＋正確さ担当の`testIsEchoedExampleMisfiresOnSubstringInLongWholeOutput`
（同ファイル:285、コミットddf9a42、`PlamoTranslator.swift`のwhole-modeバイパス/ラベルのみ行の2件修正に付随）1件。
並行していた速度担当セッションのコミットa4950ec（`Sources/GTAOverlay/OCRWorker.swift`のみ、+5/-1行）は
テストファイルを一切変更しておらず、テスト数には寄与していない）。コミット543fe5b。**実画面は今回未実施。**

**2026-12-28 11:3x再開: 残2件の検証（コード読解のみ、main.swift不触、docsのみ）**

今回はmain.swiftの編集権を持たないため、以下はいずれもコードを読んだだけの確定であり、実装はしていない。

**(a) `instruction_redrifted`経由の`show()`は#6と同じ`OverlaySuppression`ゲートを通る——確定。**
main.swift:4298-4306の`promptMatches`分岐（同一プロンプトのドリフト更新）は4301行目で
`instructionOverlay?.show(blocks: refreshed.blocks, videoSize: videoSize, obstacles: instructionObstacles)`
を呼ぶ。`instructionOverlay`は`ReadingOverlayWindow?`型（main.swift:1054の宣言）で、その`show(blocks:...)`
（ReadingOverlay.swift:98-111）の先頭は`guard !OverlaySuppression.suppressed else { return }`
（ReadingOverlay.swift:100）。543fe5bで`windowDidMiniaturize`（main.swift:2534）が直接
`OverlaySuppression.suppressed = true`を立てるようになったため、ミニマイズ中はこのゲートで
`instruction_redrifted`側の`show()`も無発火になる——#6と全く同じフラグ・同じガード文なので、
前回「分けて検証していない」としていた派生経路も543fe5bの修正で一緒に塞がれている。追加修正は不要。

なお4300/4305行目はこの`show()`呼び出しの前後で`alignOverlay()`を呼んでいるが、ミニマイズ中は
`alignOverlay`自体が手前のガード`guard let preview, let overlay, !preview.isMiniaturized else { return }`
（main.swift:7600）で即`return`するため、ここでの`alignOverlay()`呼び出しはミニマイズ中は
`suppressed`の値に一切触れない（`suppressed = !previewVisible`の行、main.swift:7610には到達しない）。
つまり`windowDidMiniaturize`が立てた`true`がこの経路によって誤って巻き戻される心配もない。

**(b) フラッピング仮説（43組・最大42.0秒）との関係——無関係と確定（構造的に排他な分岐）。**
`handleInstructionCandidate`（main.swift:4236〜）は`guard !candidates.isEmpty else { ... return }`
（main.swift:4250-4286、ここが`instructionMissCount`加算とフラッピング仮説の対象である
`screenOwnedElsewhere`/`immediateClear`/6ミス猶予のロジックを持つ）で早期returnする。
`instruction_redrifted`の分岐（4288/4298-4308）はこの`guard`を通過した後、かつ
`Self.promptMatches(text, instructionShownText)`が真の場合にのみ到達する——つまり「候補が空」
（フラッピング仮説の前提）と「候補があり前回と同一テキスト」（instruction_redriftedの前提）は
同一スキャンでは同時に成立し得ない、関数内で排他な分岐。フラッピング仮説が扱う42.0秒最大遅延・
43組の`screenOwnedElsewhere`多重判定（10:0x記載）は`OverlaySuppression`に一切触れておらず
（このパスはどのみち`candidates.isEmpty`であり`show()`自体を呼ばない）、543fe5bの修正は
この遅延に対して効果も副作用もない。両者は独立したゲート・別の未解決課題のまま。

**(c) 復帰直後の古いラベル内容の一瞬表示——`alignOverlay`の遮蔽分岐と同一特性、ミニマイズ固有の悪化要因はコード上は無し（duration差は推測、未確認）。**
状態変数の更新は`OverlaySuppression.suppressed`の値に関わらず無条件に走る——
`instruction_redrifted`分岐（main.swift:4303-4304、`instructionBounds`/`instructionShownResults`を更新）も、
新規表示分岐（main.swift:4407-4417、`instructionShownText`/`instructionShownResults`/`instructionBounds`/
`instructionOverlayShown = true`を更新したうえで4414行目の`show()`を呼ぶ）も同様。一方で描画内容
（`ReadingOverlayWindow`の`labelsView.items`）は`show()`内部でのみ更新され、`show()`自体が
`suppressed`中は丸ごとno-op（ReadingOverlay.swift:100）——つまり「アプリの状態（次に見せるべき内容）」
と「画面に実際に描かれている内容」が`suppressed`中に乖離し、復帰時の`orderFrontRegardless()`
（`alignOverlay`内、main.swift:7638/7642、占有・ミニマイズ復帰どちらも同じ経路）は内容を
再描画せずに古いキャンバスをそのまま前面化する。この乖離の発生機構自体は占有（`windowDidChangeOcclusionState`
→`alignOverlay`、main.swift:7609-7610で`suppressed`を再計算）でもミニマイズでも**コード上完全に同一**
——新しい特性ではない。

また、スキャン自体がウィンドウの可視状態を見ずに走り続ける点も両者で共通:
`screenScanIdleSkip`（main.swift:3339-3356）のアイドル判定は`capture.secondsSinceSubtitleText`と
各オーバーレイの`Shown`フラグのみを見ており、`preview.isMiniaturized`にも`occlusionState`にも一切
依存しない（grep確認、isMiniaturized/occlusionStateの参照はwindowDidMiniaturize自身とalignOverlay
内のみ）。したがって「ミニマイズ中だけスキャンが止まる／速くなる」といった非対称性はコード上存在せず、
状態の乖離が蓄積する**仕組み**は占有時もミニマイズ時も同じレートで進む。

コードから確定できるミニマイズ固有の悪化要因は無い。唯一考えられる差は「典型的な継続時間」
（占有は他ウィンドウが一瞬かぶる程度で`occlusionState`はすぐ`.visible`に戻ることが多いのに対し、
ミニマイズはユーザーが明示的に最小化を解除するまで任意の長さ続き得る）だが、これは**コードにも
診断ログにも根拠がない推測**であり、今回はそう明記するに留め、確定事項としては扱わない。
実際の継続時間分布は診断ログに`preview.isMiniaturized`/`occlusionState`の遷移時刻が記録されておらず
（今回grep確認、該当フィールド無し）、今回のログ形式では検証できない。

**未確認のまま残る点（変更なし）:** 実画面でのミニマイズ→復帰の目視確認は今回も未実施。
浮遊チップ・復帰直後の古いラベル表示のいずれも実際に目視で再現したわけではない。

`swift test`は今回docsのみの変更のため未実行（直前の11:0x時点の171 run/19 skipped/0 failuresから
コード側の変更は無いため、件数は変わらない前提）。

**2026-12-28 12:0x再開: フラッピング仮説（43組・最大42.0秒・中央値3.0秒）の根本原因調査
（main.swift編集権あり、今回のみ。コード読解と既出数字との照合のみ、新規ログ集計はしていない）**

**(d) まず確定: `immediateClear`自体のロジックは堅牢——一度ゲートが真になれば同一スキャン内で
即座にクリアする。** `handleInstructionCandidate`の空候補分岐（main.swift:4250-4286）を精読した結果、
`if immediateClear || instructionMissCount >= 6`（main.swift:4271）は`instructionMissCount`の値に
関わらず`immediateClear`が真なら無条件にその場で`clearInstructionLane`を呼ぶ。この分岐に入るには
`instructionOverlayShown || !instructionTranslatingText.isEmpty`（main.swift:4252）が真である必要が
あるが、`instructionOverlayShown`への代入は全ファイル中3箇所のみ（main.swift:1535
`stopInput`、main.swift:4223 `clearInstructionLane`、main.swift:4417 表示完了コールバック——grep確認済み）
で、中間状態を持たない単純な真偽値であり、非同期の`instructionTask`完了コールバック
（main.swift:4355-4426）も`requestID == self.instructionRequestID`（main.swift:4368、
`clearInstructionLane`が4229行目で`instructionRequestID += 1`するため不一致になる）でクリア後の
stale再表示を阻止している。**したがって「ゲートが真と判定されてからクリアが実行されるまで」の
区間そのものには遅延が入り得ない**——遅延があるとすれば、`screenOwnedElsewhere`
（main.swift:4185: `menuScreenActive || systemScreenRecent || phoneScreenRecent || phoneNow ||
bookScreenRecent`）が**最初に真になるまでの時間**の側にあるはずだと的を絞った。

**(e) 新しく見つけた経路: `phoneScreenRecent`/`systemScreenRecent`の唯一の更新元が、
`scanForInstruction`自身の`promptSeenAt`更新によって最大数十秒ブロックされ得る。**
`lastSystemScreenAt`/`lastPhoneScreenAt`への代入は全ファイル中main.swift:3697-3698の2行のみ
（grep確認済み）で、いずれも`maybeAutoRead()`（main.swift:3358〜）の本体内、かつ
`screen.system`/`screen.phone`（image+text判定、addendum 79で`scanForInstruction`自身のテキスト
のみの`PhoneCues.isPhone`が見逃す画面を拾うために導入された方のシグナル）が真の場合にのみ到達する。
ところが`maybeAutoRead`の冒頭ガード（main.swift:3369）:
```
if Date().timeIntervalSince(promptSeenAt) < 3, !menuScreenActive { return }
```
は、`promptSeenAt`（`scanForInstruction`内、main.swift:4118で`promptsSeen`——
`!promptBlocks.isEmpty`、ボタンプロンプト形状のブロックが見えた時のみ——が真の時だけ更新）が
3秒以内に更新されていて、かつ`menuScreenActive`がまだ真でない限り、**関数全体を即return**する
（addendum 5/10のコメント、main.swift:3362-3368の通り、ゲームプレイ中のプロンプトスキャンに
画面OCRゲートを独占させる意図的な設計——`screenOCRInFlight`は`scanForInstruction`と
`maybeAutoRead`共有の単一フラグ、main.swift:1066/3388/3953で確認済み）。
つまり**同一画面上でボタンプロンプト形状のOCRブロックが見え続ける限り、3698行目へは一度も到達せず、
`lastPhoneScreenAt`/`lastSystemScreenAt`は更新されない**。これは`PhoneCues.isPhone`がその場で
見逃す画面（addendum 79が修正した「news article」「Instagramライクなコメント欄」のような、
"messages"/"send"/"scroll"/"back"の文字列を持たない電話・システム画面）でだけ効く——
`phoneNow`（main.swift:4167の`PhoneCues.isPhone(blocks)`、現在フレーム判定）が真の画面は
`screenOwnedElsewhere`に直接ORされる（main.swift:4185）ため、この経路に依存しない。

**整合性（推測含む、明記）:** この機構は「画面が実際に切り替わってから`screenOwnedElsewhere`が
初めて真になるまで」の遅延を説明するもので、**最小3秒**（`promptSeenAt`の3秒猶予そのもの）という
下限が、既出の中央値3.0秒とほぼ一致する点は coincidence ではなく構造的な一致の可能性が高いと判断した
——ただし実際のログで`promptSeenAt`/`lastPhoneScreenAt`/`lastSystemScreenAt`の値を突き合わせて
いないため確定ではなく**推測**。最大42.0秒の側は、`promptBlocks`がノイズ的に出続けて`promptSeenAt`
が毎スキャン再延長され続けるケース、または`maybeAutoRead`自身の処理停滞（addendum 49のコメント、
main.swift:3678-3680「eleven small Gemma calls took 45 s on the memorial page」——同じ関数内の
別分岐での実例）と桁が合うという**状況証拠**であり、これも推測。

**未解明のまま残る矛盾（正直に明記）:** 10:0x節で検討・棄却された実例1（session-CF4799BC、
`instruction_skipped_menu`が7回連続でゲート真のまま出続けたように見える）は、本仮説(e)でも説明
できない。(e)は「ゲートが初めて真になるまで」の遅延であり、「ゲートが真になった後も複数スキャン
持続する」ことの説明ではない——(d)で確認した通り、一度`screenOwnedElsewhere`が真になればその
スキャン内で即クリアされるはずだからである。実例1のログは`chip_shown`/`miss_count`フィールド
追加（95df8c7/543fe5b）より前のものなので、7回の連続ログがその裏で「クリア→再表示のフラップ」を
含んでいたのか、本当にクリアされないまま持続していたのかを今の手持ちログからは判別できない
（診断セッション最新は2026-12-27 22:07のまま、新規プレイデータなし、今回も変わらず）。
そのため本節(e)は**43組・42.0秒・3.0秒の一部を説明し得る新しい候補**として記録するに留め、
全件を説明する確定原因としては扱わない。

**今回の判断: 実装はしない。** (e)で見つかった経路は、仮に対処するなら
「`maybeAutoRead`のaddendum 5/10猶予から`screen.phone`/`screen.system`検出だけを除外する」
「`phoneScreenRecent`/`systemScreenRecent`に`scanForInstruction`非依存の独立した軽量検出を持たせる」
のような、OCRゲートの奪い合いという**別の、既に意図的にチューニングされたトレードオフ領域**
（addendum 5/10/22、ゲームプレイ中のプロンプトスキャン優先 vs メニュー/電話検出の即応性）に手を
入れる判断になり、「ゲート真判定時は即時に消すという本来の意図の回復」という今回の作業範囲を超える
仕様判断が要る。また実例1の矛盾が未解明のままである以上、この経路を変更しても43組のうち何組に
効くか自体が分からない。したがって`maybeAutoRead`/`promptSeenAt`/`screenOwnedElsewhere`関連の
コードは一切変更していない。次回判断材料: (1)新しい診断セッションで`chip_shown`/`miss_count`
付きの`instruction_skipped_menu`/`_phone`ログを読み、実例1型のパターンが「真に持続」か「フラップ」
かを切り分ける、(2)切り分けられたら(e)の該当分だけ`maybeAutoRead`側の猶予条件を調整するか、
あるいは別の未発見経路を探すかを判断する。

`swift build`/`swift test`は今回コード変更が無いため実行していない（直前の171 run/19 skipped/
0 failuresから変化なしの前提）。**実画面でのフラッピング再現確認は今回も未実施。**

### 9.2 左右重複

**H1（本命）**: `dedupedBlocks`（main.swift:958、コメント自体が「短い文が左右に"二枚"として割れる」というこの症状
そのものを過去に記録済み——Vision OCRが同じ行を重なった2つのバウンディングボックスとして返すことがある）は、
呼び出し箇所が**main.swift全体で1箇所のみ**（main.swift:3538、自動読み取り(`maybeAutoRead`)経路）。これを使わず
直接`ScreenOCR.mergeSentenceBlocks`/`recognizeBlocks`の結果を使う経路が最低2つ残っている:
手動読み取り`translateScreen`（main.swift:3117起点、約3188-3212でOCR結果を直接`presentReading`に渡す）と、
指示チップスキャン`scanForInstruction`（main.swift:3828起点、4065で`dedupedBlocks`を経由せず
`handleInstructionCandidate`へ）。同一視覚テキストがVisionに2つの重なったボックスとして返るのは手動/指示レーンでも
起こり得るはずで、`dedupedBlocks`が1箇所にしか配線されていないこと自体が、この症状が自動読み取り以外の経路で
まだ起こり得ることの直接証拠になる。

**H2（副次）**: `dedupedBlocks`のキーは行ごとに`cleanReadingLine`で正規化した文字列（bounds非依存、main.swift:960-966）
なので、Visionが返す2つの重複ボックスのテキストそのものが微妙に異なれば（OCRノイズでどちらかに余分な文字/欠落が
ある場合）自動読み取り経路でもこの関数は重複と認識できずすり抜ける——addendum 60が`ReadingLabelsView.isSameSource`
（ReadingOverlay.swift:153-158）に実装したのと同じ「OCRゆらぎ」が、`dedupedBlocks`側には同等のファジーマッチが無い。

**確定/棄却に必要な観察**: 再現時、まず重複がどの経路（自動/手動/指示チップ）で出たかを特定する——自動読み取り
経路以外ならH1が直接の原因（配線漏れ）。自動読み取り経路で出たならH1は棄却されH2を見る：重複した2つの表示の
生OCRテキストが完全一致かどうかを、そのときの診断ログ（`reading_block_translated`等、source欄）で確認する。
完全一致ならH2も棄却（別の原因）、微妙に異なればH2が確定。

**配線結果（2026-12-28 07:35、コード変更あり、実画面未確認）**: 手動読み取り`translateScreen`
（main.swift:3214、現行行番号）に`dedupedBlocks`を配線した——下流の`CoverPlates.layout`/`PhonePlates`は
bounds重なりでしかスキップ判定せず、`ReadingLabelsView.show(blocks:)`はテキストでの重複排除を一切しない
ことを確認済みで、配線前後の意味は自動読み取りと揃う（境界テスト3件: 完全一致重複の除去/異なる文の保持/
phoneモードのプレビュー行区別、Tests/GTAOverlayTests/ReadingCleanupTests.swift）。指示チップ`scanForInstruction`
（main.swift:3911起点）には**配線していない**——`blocks`から`topBlocks`/`bottomBlocks`/`promptBlocks`/
`choiceBlocks`/`cardBlocks`の5つが別々の位置/形状基準で派生し、カテゴリ間はbounds重なりで排他しているが
同一カテゴリ内の短い定型文（"SELECT"/"BACK"等の操作ヒント）が画面上の別要素として正当に繰り返される
ケースと、Vision重複ボックスによる非正当な繰り返しを`cleanReadingLine`のテキスト一致だけでは区別できない
と判断し、誤って正当なブロックを落とすリスクを取らなかった。実画面での左右重複再現確認はまだ行っていない。

### 9.3 PUT BACK未訳

**前提（今回確認済み、読み取りのみ）**: `data/reading-terms.json:1040`に`"put back": "戻す"`は既に存在し、
Application Support側のコピー（`~/Library/Application Support/GTAOverlay/reading-terms.json`、mtime 22:12:25）にも
同じ行があり、リポジトリ側（mtime 21:40:41）より新しい＝同期済み。現在実行中のプロセス（PID 89240/89209、起動
20:19PM）はこの2回の同期より前から動いている。

**H1（本命）**: 20:42の報告は、この同期以前・addendum 68以降が未反映の17:44ビルドのプロセス寿命内で出たもので、
現在実行中のプロセス・現在のデータでは再現しない可能性が高い（前回パスの session-5D64C603 全文grepで"put back"の
生OCRテキスト自体が0件だったことと整合）。

**H2（本命、H1と排他ではない）**: `main.swift:3071-3080`の`readingTerms`と`main.swift:3090-3098`の`nameVariants`は
いずれも**`static let`でプロセス初回アクセス時に1回だけ**Application Supportからファイルを読む実装で、ファイル
監視・再読み込みが無い。つまり「データファイルはリビルド無しで更新できる」という設計コメント（main.swift:3069）は
真だが、「**今動いているプロセスに**無反映で」という限定が付く——起動済みプロセスの初回読み取りより後に
同期されたエントリは、そのプロセスが生きている間は一切反映されない。"put back"自体は2026-12-26からの既存エントリ
なので今回の同期タイミングとは無関係の可能性が高いが、**今後のデータ修正一般**に対してこの経路が刺さることは
構造的に確定している。

**確定/棄却に必要な観察**: 次回実画面で"PUT BACK"相当のUIラベルを意図的に映し、翻訳されるか見る。(a) 訳されれば
H1が確定（古いプロセス由来で、現行は問題なし）。(b) 訳されなければ、アプリを再起動してから同じ画面を再度見る——
再起動後に直れば H2 が確定（データは正しいがプロセスが古いキャッシュを抱えている）。(c) 再起動後も訳されなければ
H1・H2 双方棄却、辞書以外（OCRノイズによる完全一致はずれ等、既存の別メモの論点）を疑う必要がある——いずれの
枝でも、今回は**コードもデータも変更していない**ので対症療法の特殊分岐は増えていない。

## 10. flushWithMetadata() 配線見送り（2026-12-28 07:xx、コード未変更）

`SubtitleChangeDetector.flushWithMetadata()`（43451f7）は `main.swift` の `flushDetectorAtStop()`
（main.swift:1492）から未呼び出しのまま。配線を試みたが見送った：呼び出し元の`stopInput()`
（main.swift:1497）は `flushDetectorAtStop()`（1542行目で呼ばれる）の時点で既に
`overlay = nil`（1524行目）・`preview = nil`（1541行目）・`source = nil`（1521行目）済みで、
直後の1548-1549行目で`translationTask?.cancel(); translationTask = nil`が走る。ここで
`TranslationJob`を組んで`enqueueTranslationJob`に通しても、(a)`overlay?.show(...)`
（main.swift:2002付近）はoverlayがnilなので無発火、(b)翻訳タスク自体が数行後に強制
キャンセルされる——配線しても「停止後にもう一枚字幕を出す」効果は出ず死んだコードになるか、
それを機能させるには`flushDetectorAtStop()`をoverlay/source解体より前に動かす必要があるが、
それは「stopで最後の字幕を出す」という表示仕様変更であり実画面確認なしに判断できないため、
配線せず報告のみ。`observe()`呼び出し（main.swift:1653）もconfidenceのみ渡していてtop/videoSizeは
常にnilのまま（未着手）。

## 11. 空翻訳時の英語原文フォールバック監査・修正（2026-12-28、acc14対応）

**確定事実**: 読み物レーン（`translateReadingBlockUncached`, main.swift）に英語原文を
そのまま表示する経路が2箇所あった。(a) 行単位の散文パス（旧main.swift:6546-6553）:
`isSpuriousProfanity`該当または翻訳が空のとき`out.append(source)`——acc14の
Lucia/Moses Watkins長文未訳はこの経路。(b) トークン行（ワードローブタブ等の
全角大文字ラベル行、旧main.swift:6439/6441）: 単語ごとの翻訳が spurious profanity
または`resolveLabelTranslation`失敗（nil）のとき`words.append(word)`で原語を挿入。
字幕レーンは既にaddendum 34（2026-12-08ユーザー決定）で「訳せない行は出さず直前の
表示を保持」に倒れており、この経路は字幕レーンには存在しない（`translator.translate`が
空/未訳を例外として投げ、catchが表示をスキップするため構造的に原文表示に落ちない）。

**修正**: 新しい純関数`AppDelegate.readingLineOutput(source:translation:)`
（main.swift、`isSpuriousProfanity`の直後）が「nilなら表示しない」を一箇所に集約。
上記(a)(b)双方をこれ経由に変更——スレッショルド・抑制ロジック(`isSpuriousProfanity`
自体)は変更していない。境界テスト`testReadingLineOutputNeverFallsBackToSource`
(Tests/GTAOverlayTests/ReadingCleanupTests.swift)を追加。`swift build`清潔、
`swift test`166実行/19スキップ/0失敗。**実画面未確認**。

**スコープ外で発見・未修正**: 命令チップレーン（`translateInstruction`,
main.swift:5300-5335、addendum 11, 2026-12-02ユーザー決定）は意図的に逆方向の
判断——「空訳のプロンプト行は原文(人名など)をそのままチップに出す、無音で消える方が
悪い」。読み物/字幕レーンの「原文を出さない」規則と正面から矛盾する既存の確定済み
仕様判断であり、今回のタスク範囲（読み物・字幕レーン）外のため未変更。どちらのレーンの
規則を命令チップにも適用すべきかはユーザー判断が必要（選択肢: 現状維持／addendum 11を
撤回して読み物レーンと同じ「出さない」に統一）。

## 12. observe()のtop/videoSize未配線を確定（2026-12-28、コード未変更）

**課題**: §10末尾の指摘（`observe()`呼び出しがconfidenceのみ渡していてtop/videoSizeは
常にnilのまま）について、実値の入手可否と配線要否を確認した。

**実値は入手可能**: 呼び出し元のクロージャ（`source.onResult`、main.swift:1627起点、
`observe()`呼び出しはmain.swift:1675-1677）はその時点で`result.top`（CGFloat、
main.swift:12）・`result.videoSize`（CGSize、main.swift:13）を既に保持しており、
同じクロージャ内の数行後（通常確定パス、main.swift:1748-1751、及び収集モード、
main.swift:1721-1723）で`TranslationJob`/`collectLine`に直接渡している。
`observe(_:at:confidence:top:videoSize:)`（SubtitleChangeDetector.swift:60-62）の
シグネチャは`top: CGFloat? = nil, videoSize: CGSize? = nil`を受け取れるので、
`result.top`/`result.videoSize`をそのまま渡すこと自体は技術的に可能。

**配線しても消費側が無い（死んだ配線になる）**: `observe()`に渡したtop/videoSizeは
`pendingFastPath`（SubtitleChangeDetector.swift:45-46）にのみ格納される。これを
読むのは3箇所——(1) `resolvePendingFastPath`（同58-61行、現171-177相当）は
`pending.text`/`.confidence`/`.seenAt`だけを使い、top/videoSizeは読まない。
(2) `finalizePendingFastPath`（同145-152行）も`pending.text`しか使わない。
(3) `flushWithMetadata()`（同171-177行）だけがtop/videoSizeを`FlushedCandidate`
として返す——が、main.swift側で`flushWithMetadata()`を呼んでいる箇所は**ゼロ**
（`grep`で確認済み）。唯一のEOF/stop経路`flushDetectorAtStop()`（main.swift:1504-1505）
は`detector.flush()`（テキストのみ返す版）を呼んでおり、§10で記録した通り
`flushWithMetadata()`への切替は「stopで最後の字幕を出す」という表示仕様判断を伴うため
見送り済みのまま。さらに通常の確定パス（totalSightings>=2/3、
SubtitleChangeDetector.swift:106-111）は`observe()`の戻り値`changed`（テキストのみ）を
使い、呼び出し元main.swiftはそのフレームの`result.top`/`result.videoSize`を**独立に**
`TranslationJob`へ渡しているので、そちらも`observe()`に渡したtop/videoSizeを必要と
しない。したがって現状のコンシューマ全体を見ても、`observe()`にtop/videoSizeを渡す
変更は値を`pendingFastPath`に格納するだけで、どの経路からも読み出されない。

**結論**: 実装しない。値は入手可能だが、配線しても死んだコードになるだけで表示挙動は
一切変わらない。境界テストで固定すべき「伝わる」経路が存在しないため、テストも追加しない。

**将来配線する場合の最小差分案**: (1) §10の`flushDetectorAtStop()`を
`flushWithMetadata()`に切り替える仕様判断（停止時に最後の字幕を出すか）がユーザーに
より先に決まること。(2) それが決まった上で、main.swift:1676の`observe()`呼び出しに
`top: result.top, videoSize: result.videoSize`を追加する1行差分。(3)
`flushDetectorAtStop()`側で`FlushedCandidate.top/.videoSize`を使い`TranslationJob`を
組む差分（overlay/source解体順の扱いは§10の論点のまま未解決）。(2)単独の着手は
(1)(3)なしでは無意味なので、3つはセットで決まるまで保留するのが妥当。

## 13. slice7並走比較ログの実データ監査（2026-12-28 18:xx、コード未変更）

**課題**: §8のスライス7で`display_core_slice7_compare`イベント（9呼び出し箇所、
main.swift:3522, 3540, 3571, 4719, 4725, 4755, 4761, 4774, 4795, 4984, 6064, 6090の
計12箇所——うち`slot`値は`auto_read_book_hold`/`auto_read_growth_hold`/
`menu_bounds`/`book`/`phone`/`generic`/`reading_ttl`/`phone_bounds`/
`phone_bounds_known_overlap`の9種）を配線した。本節は実ログを集計し、
coordinator側に実データを持たせる置き換えに進めてよいかを数字で確定する。

**抽出条件**: ログ出力先は`DiagnosticLogger.init()`
（Sources/GTAOverlay/DiagnosticLogger.swift:48-52）が決める
`~/Library/Application Support/GTAOverlay/diagnostics/session-<UUID>.jsonl`。
そこに存在する全セッションファイルに対し`grep -h "display_core_slice7_compare"`を
実行した。

**結果——該当イベント0件、かつ実アプリのセッションも0件**:
同ディレクトリには31個の`session-*.jsonl`が存在するが、うち中身のある20個は
いずれも75バイト・1行のみで、内容は全セッション共通で
`{"phase":"detected",...,"confirm_latency_ms":...}`の1件だけ。
`"detected"`フィールドを書くのはmain.swift:1769
（`self.logger.record("detected", id: job.id, seconds: seconds, ...)`）の
1箇所のみだが、この1行だけで他のどのphaseも一切出ていないセッションというのは
実アプリの実行パターンとして成立しない（録画開始・字幕検出・翻訳要求など他のphaseが
必ず伴う）。一方`Tests/GTAOverlayTests/DiagnosticLoggerTests.swift:24,32`は
`DiagnosticLogger()`を実インスタンス化して`logger.record("detected", fields:
["confirm_latency_ms": confirmLatencyMs as Any])`を呼ぶテストで、これは
モックを使わず本物のファイル書き込みを行う（テスト専用の出力先切替は無い）。
実際、全20ファイルの更新時刻は本日のswift test実行時刻（17:58〜18:09、本監査中に
実行した`swift test`でさらに1件増え21個になった）と一致する。
したがって**これらは全てDiagnosticLoggerTestsの副産物であり、実アプリのセッションは
本日1件も存在しない**——アプリの起動・再起動は本課題の厳守事項で禁止されているため、
今回の監査期間中に実データが生じる経路は最初から無かった。`display_core_slice7_compare`
側のログ条件や呼び出し箇所そのものに欠陥があって出力されていないのではなく、
単に実アプリが一度も走っていないことが0件の原因であると切り分けられる。

**食い違いは実データ以前に構造的に0件——コードで確定済み**: 仮に実セッションログが
あったとしても、`existing`と`coordinator`の食い違いはログ分析では検出できない。
`isStillValid(by:echoing:)`（DisplayCoordinator.swift:104-106）の実装は

```swift
func isStillValid(by judgment: ReadingValidityJudgment, echoing verdict: Bool) -> Bool {
    verdict
}
```

で、引数`verdict`をそのまま返す恒等関数。9呼び出し箇所はすべて
`"existing": <値>, "coordinator": self.displayCoordinator.isStillValid(by: ...,
echoing: <同じ値>)`の形（例: main.swift:3522-3525）で、`coordinator`フィールドは
`existing`と全く同じ変数を2回ログに書いているだけ。DisplayCoordinator.swift:93-103の
コメント自身も「スライス3〜5が統合したのは各レーンの『クリア』だけで、5判定が実際に
読む指紋・座標・タイムスタンプの『読み取り』側はまだ移していない」と明記しており、
coordinatorは比較に使える独立状態を何も持たない。よって食い違い件数は実データの
有無によらず常に0であり、ログがあっても無くても今回の問いには答えが出ない。

**結論**: 実データは無い（理由はアプリ未起動、§13本文）。かつ実データがあっても
現状のコードでは食い違いを検出できない（理由はisStillValidが恒等関数、同上）。
したがって本スライスのログだけではcoordinator実データ化の判断材料にならない。

**coordinator実データ化に進むための前提条件**（現状からの差分として次に必要な物）:
(1) 5判定（§3.2、ReadingValidityJudgment各ケース）が実際に読んでいる状態——
`lastAutoReadFingerprint`/`autoReadShownTexts`（continuationOverlap）、
`menuShownBounds`/`phoneShownBounds`（boundsDrift）、
`lastReadingValidationAt`（validationTTL）、既存の指紋ミスカウンタ
（fingerprintMissCount）——をAppDelegateの個別変数からDisplaySlotStateの
フィールド（bounds/fingerprint/shownAtは既にスキーマにあるが未代入、
DisplayCoordinator.swift:30-37）へ実際に移し替える、スライス3〜5がまだ着手して
いない「読み取り」側の統合。(2) (1)の後、`isStillValid(by:echoing:)`を恒等関数から
実判定（coordinator自身のslots[...]を読んで5判定のいずれかを計算する関数）に
置き換える。(3) (2)が入った状態で実アプリを複数セッション走らせ、
`existing`（呼び出し側の既存ロジック）と`coordinator`（新判定）が独立した計算に
なった後で初めて、本節と同じ集計が意味を持つ比較になる。(1)(2)なしに実アプリの
ログだけ集めても、恒等関数である限り結果は変わらない。

### 13.1 前提条件(1)の第一歩: 5判定の依存状態棚卸しと最小依存1件の移行（2026-12-28）

上記(1)を5判定すべて一度にやるのは一歩として大きすぎるため、まず依存状態が最も
小さい1判定を選んで独立計算できる形にした。各判定が実際に読む状態をfile:lineで
棚卸しすると：

| # | 判定 | 読む状態 | 個数 |
|---|---|---|---|
| 1 | fingerprintMissCount | `readingMismatchCount`（main.swift:4689 incl.）、`readingShownFingerprint`（main.swift:4583）、`autoReadShownFingerprint`（main.swift:1247）、`bookReader?.isVisible`（main.swift:4712）、`phoneShownKeys`（main.swift:4745）、`screenKindTracker.stable`（#5を内部参照、main.swift:4718,4754） | 6 |
| 2 | continuationOverlap | `autoReadShownTexts`（main.swift:429）、`lastAutoReadFingerprint`（main.swift:1244）、`pendingAutoReadTexts`、jaccard 0.15/0.75・containment 0.8の3閾値（main.swift:3520,3538-3539） | 4 |
| 3 | boundsDrift | `phoneShownBounds`（main.swift:5920）、`menuShownBounds`（main.swift:5930）、各0.012/0.02許容差（辞書2本・キー別） | 2（ただし辞書） |
| 4 | validationTTL | `lastReadingValidationAt`（main.swift:1123）、`readingValidatedSignature`（main.swift:1134、`screenChangedSinceReadingValidation()`経由でCaptureSourceの`latestFullSignature`も参照）、`autoReadBusy`、`readingOverlayShown\|\|readingPanelAutoShown`、15秒定数（main.swift:4950-4953） | 4 |
| 5 | screenKindDebounce | `screenKindTracker.stable`（main.swift:4644宣言、main.swift:4718,4754で参照） | **1** |

**選定根拠**: #5が唯一、読む状態が1個だけ（`ScreenKindTracker.stable`、
`Sources/GTAOverlay/ReadingDisplayState.swift`で既に2スキャン確認のデバウンス済み）で、
かつ閾値や辞書を伴わない単純な等価比較（`stable == .book` / `== .phone`）。他の4判定は
いずれも2個以上の状態、または辞書・複数閾値を伴い、1ステップで移すには大きすぎる。
よって#5を今回の移行対象に選んだ。

**実装**（DisplayCoordinator.swift範囲のみ、main.swift・CaptureSource.swift・辞書系は無改変）:
`DisplayCoordinator`に`observedScreenKind: ScreenKind`を追加し、
`observeScreenKind(_:)`で更新、`isScreenKindValid(for:) -> Bool?`で
`.readingContent(.book)`→`observedScreenKind == .book`、
`.readingContent(.phonePlates)`→`observedScreenKind == .phone`、
それ以外のスロットは`nil`（この判定を使わないため）を返す。`DisplaySlotState`の
フィールド（bounds/fingerprint/shownAt）には何も足していない——#5の読む状態が
スロットごとの値ではなく、スロット種別（`.book`/`.phonePlates`というcase自体）と
1個の共有デバウンス値の比較でしかないため、§6.4のフィールドに対応物が無いのは
欠落ではなくこの判定の性質そのもの。

**等価性の境界テスト**（Tests/GTAOverlayTests/DisplayCoordinatorTests.swift）:
`testScreenKindJudgmentMatchesScreenKindTrackerAtEveryStep`が実際の
`ScreenKindTracker`インスタンスへbook/phone混在のフリッカー列を`observe`しつつ、
その`stable`を毎回`observeScreenKind`へミラーし、`isScreenKindValid(for:)`が
`revalidateReadingChips`のインライン比較（main.swift:4718,4754相当）と全ステップで
一致することを確認（デバウンス境界——単発の矛盾スキャンでは切り替わらない点も含む）。
`testScreenKindJudgmentIsNilForSlotsThatDoNotUseIt`がこの判定を使わない5スロット全てで
`nil`になることを確認。swift test: 196実行・19 skip・0失敗（2026-12-28、コミット
前時点）。

**main.swiftへの配線に必要な最小差分案**（今回は実施せず、案のみ記録。main.swiftは
正確さ担当の編集権のため）:
1. `noteScreenScanForMenu`内、`screenKindTracker.observe(...)`呼び出し直後
   （main.swift:4672）に`displayCoordinator.observeScreenKind(screenKindTracker.stable)`
   を1行追加。
2. `revalidateReadingChips`のbook分岐（main.swift:4718,4725）・phone分岐
   （main.swift:4754,4761）のログ内`coordinator:`引数を、現行の
   `displayCoordinator.isStillValid(by: .screenKindDebounce, echoing: <値>)`から
   `displayCoordinator.isScreenKindValid(for: .readingContent(.book))`（book側）/
   `.readingContent(.phonePlates)`（phone側）に差し替える——ここで初めて
   `coordinator`フィールドが`existing`と独立した値になり、§9.1の食い違い集計が
   意味を持つ。
3. (1)(2)の後も`existing`側の分岐・クリア呼び出しは一切変更しない（本判定は
   まだ観測専用、置き換えはしない）。

**未確認事項**: 実アプリでの実画面確認は未実施（起動禁止のため）。上記配線案
(1)(2)はコード上の計画であり、main.swiftへ実際に適用・実行して`existing`と
`coordinator`が実データ上でも一致するかはまだ確認していない。残り4判定
（fingerprintMissCount/continuationOverlap/boundsDrift/validationTTL）の移行は
今回の範囲外（依存状態がより大きいため次回以降の課題として残す）。

### 13.3 前提条件(1)の第二歩: boundsDriftの読み取り状態の移行（2026-12-28（月）続き）

§13.1の表で次に依存状態が小さかった`boundsDrift`（§3.2 #3）を移した。まず
呼び出し箇所を棚卸しし直すと、§13.1の表（2個・辞書2本）は呼び出し箇所の数を
数えていなかったことが判明した——実際は**3箇所**で、うち2箇所は閾値が同じだが
1箇所だけ違う:

| 呼び出し箇所 | file:line | 読む辞書 | 閾値 |
|---|---|---|---|
| menu_bounds | main.swift:3561-3570（`drifted`算出は3567-3569） | `menuShownBounds`（main.swift:5945宣言） | center 0.012×2・width 0.02 |
| phone_bounds | main.swift:6063-6072（`drifted`算出は6075-6077） | `phoneShownBounds`（main.swift:5935宣言） | center 0.012×2・width 0.02 |
| phone_bounds_known_overlap | main.swift:6096-6105（`drifted`算出は6102-6103） | `phoneShownBounds`（同上） | center 0.03×2のみ（width不問） |

（§13.1時点の「main.swift:5920,5930」は旧HEADでの行番号——直後のコミットで
main.swiftの行がずれており、宣言行は現在5935/5945。中身ではなく参照先は
不変。）どの呼び出しも形は同じ：`guard let shown = dict[key] else { 未ドリフト
(false) }`のあと、`abs(shown.midX/midY/width - candidate.midX/midY/width) >
閾値`をORで束ねる。キー導出（`matchMemoryKey`/`phoneMemoryKey`、platedKeysへの
あいまい一致）は呼び出し側の責務として残し、今回移したのは「キーを引いた後の
しきい値比較そのもの」だけ——#5で`ScreenKindTracker.stable`の比較を移した
のと同じ切り分け方。

**実装**（`DisplayCoordinator.swift`のみ）: 新規`observeShownBounds(_:for:)`が
`DisplaySlotState.bounds`（§6.4で既にスキーマにあったが#5同様まだ誰も
代入していなかったフィールド）へ`.readingContent(.menuCover)`／
`.readingContent(.phonePlates)`それぞれの辞書をミラーする。新規
`isBoundsDriftValid(for:key:candidate:centerTolerance:widthTolerance:)`が
上記3箇所共通の形（キー欠落は未ドリフト=true、center/width比較をOR）を
`centerTolerance`/`widthTolerance`（`nil`でwidth不問）を引数化して再現し、
`.menuCover`/`.phonePlates`以外のスロットには`nil`を返す（#5の
`isScreenKindValid`と同じ「適用対象外はnil」規約）。新規の辞書フィールドは
追加していない——既存の`DisplaySlotState.bounds`を使っただけ。main.swift・
CaptureSource.swift・辞書系は無改変。

**等価性の境界テスト**（`DisplayCoordinatorTests.swift`、4件追加）:
`testBoundsDriftValidMatchesInlineCenterAndWidthCheck`が menu_bounds/
phone_bounds共通の閾値（center 0.012、width 0.02）をmenuCover/phonePlates
両スロットで、`testBoundsDriftValidMatchesInlineCenterOnlyCheck`が
phone_bounds_known_overlapの閾値（center 0.03、width不問）を検証。どちらも
しきい値ちょうど（`> ` であって `>= ` でない境界）・1ピクセル超過・
width単独ドリフトの各境界を、main.swiftの該当3箇所から書き写した式
（`inlineValid`ローカル関数、本テストファイル内）と突き合わせる。
`testBoundsDriftValidIsNilForSlotsThatDoNotUseIt`が適用対象外5スロット全てで
`nil`を確認。swift build／swift test: 200実行・19 skip・0失敗（#5時点の
196から+4、全て今回追加分）。

**等価性保証の限界（正直な注記）**: #5の境界テストは実際に使われている
`ScreenKindTracker`インスタンスを駆動して比較したが、boundsDriftの3箇所の
算出式はmain.swiftのprivateなクロージャ内にあり、抽出も呼び出しもできない
（main.swift無改変の制約のため）。したがって今回のテストはmain.swiftの
コードを実行して比較したのではなく、**その式を書き写した`inlineValid`と
突き合わせている**——転記ミスがあれば転記ミスごと「一致」してしまう弱い
保証である。閾値（0.012/0.012/0.02、0.03/0.03）と演算子（`abs(...) >`、
`||`で連結）は本セッションで直接file:lineを読んで確認した値そのままであり、
各クロージャは1行のOR式のみで分岐や副作用を含まない単純さから、転記誤りの
リスクは#5よりは高いが低いと判断して実装した。より強い保証を得る方法は、
main.swiftの3箇所を小さなpublic関数（例:
`static func boundsDrifted(shown:candidate:centerTolerance:widthTolerance:)
-> Bool`）へ抽出してテストから直接呼ぶことだが、それはmain.swift編集を
伴うため今回のスコープ外（他担当の編集権）。

**main.swiftへの配線に必要な最小差分案**（今回は実施せず、案のみ記録）:
1. `menuShownBounds`/`phoneShownBounds`への書き込み箇所（addendum 3/10/65の
   各setter）の直後に、`displayCoordinator.observeShownBounds(menuShownBounds,
   for: .readingContent(.menuCover))`／`observeShownBounds(phoneShownBounds,
   for: .readingContent(.phonePlates))`を追加——辞書が更新されるたび
   ミラーする必要があるため、#5の「1箇所に1行」より書き込み側の箇所数は
   多くなる（menuShownBoundsへの代入箇所・phoneShownBoundsへの代入箇所を
   今回は数え上げていない。これも次回棚卸しが要る）。
2. 3箇所の`let drifted = ...`算出を
   `!(displayCoordinator.isBoundsDriftValid(for: <slot>, key: <same key>,
   candidate: block.bounds, centerTolerance: <0.012 or 0.03>, widthTolerance:
   <0.02 or nil>) ?? true)`相当に差し替え、ログの`coordinator:`引数もそこから
   取る値に変える——ここで初めて`existing`と`coordinator`が独立した値になる。
3. (1)(2)の後も`existing`側の分岐・辞書そのものは変更しない。

**未確認事項**: 実アプリでの実画面確認は未実施（起動禁止のため）。上記の
転記方式の境界テストがmain.swiftの実コードと食い違わないことはコードの
目視比較のみで確認しており、実アプリの実データでの突き合わせは未実施。
書き込み側（辞書への代入箇所数）の棚卸しは次回へ持ち越し。残り3判定
（fingerprintMissCount/continuationOverlap/validationTTL）の移行は今回の
範囲外。

### 13.4 前提条件(1)の第三歩: validationTTLの読み取り状態の移行（2026-12-28（月）18:46再開）

§13.1の表で残っていた`validationTTL`（§3.2 #4）を移した。

**(1) 読む状態の棚卸し（再点検・file:line）**:

| 状態 | file:line | 備考 |
|---|---|---|
| `lastReadingValidationAt`（タイムスタンプ） | main.swift:1123宣言 | `didSet`（1124-1129）が非nil代入時のみ下の行を更新 |
| `readingValidatedSignature` | main.swift:1134宣言 | 上記`didSet`経由でのみ書き込まれる（直接代入箇所なし、grep確認済み） |
| `CaptureSource.latestFullSignature` | main.swift参照は`screenChangedSinceReadingValidation()`（main.swift:1135-1138）経由、実体はCaptureSource.swift:323 | 外部ファイル（無改変対象）の読み取り専用参照 |
| `autoReadBusy` | main.swift:1243宣言 | 判定自身の入力（busyなら常に有効側へ倒す） |
| `readingOverlayShown \|\| readingPanelAutoShown` | main.swift:1060, 1252宣言 | この判定の適用可否ゲート（「表示中か」）であって判定本体の入力ではない——§13.1/13.3同様、coordinator側には移さずcall site側に残す設計判断（詳細は下記実装節） |
| 15秒の定数 | main.swift:4954 | リテラル、個数に数えない（§13.1/13.3の閾値と同じ扱い） |

**呼び出し箇所の数え直し**（前回boundsDriftで棚卸し記載が実際の箇所数と食い違っていたため、鵜呑みにせず`grep`で数え直した）: この判定がリードされる箇所は**1箇所のみ**（main.swift:4952-4991、`healthTick`内）——§8のスライス7表が既に「`healthTick`TTL(1箇所)」としていた記載は再確認の結果そのまま正しかった（boundsDriftのときのような食い違いは今回は無し）。念のため"> 15"の全出現を確認し、main.swift:4993の"> 15"は別レーン（instruction TTL、addendum 78で既に`clearInstructionLane`へ統合済み、§3.3参照）であってこの判定の対象外であることも確認した。また main.swift:4918-4923 の`screenChangedSinceReadingValidation()`呼び出しはTTLとは別の独立した消去経路（`capture.isSubtitleOCRStalled`起点、"screen_changed_during_stall"）であり、validationTTL判定の呼び出し箇所には数えない。

**書き込み側（`lastReadingValidationAt`への代入）の棚卸し**（§13.3が持ち越した「書き込み箇所数」を今回は数えた）: `Date()`を代入する箇所が**9箇所**（main.swift:3321, 3527, 3545, 3890, 4769, 6044, 6063, 6242, 6244）、`nil`を代入する箇所が**2箇所**（main.swift:1519, 4990）、計11箇所。すべての代入箇所で、同じ1個の`lastReadingValidationAt`/`readingValidatedSignature`ペアを本/電話/メニュー/メッセージカードの区別なく共有しており、§3.2 #3/#5のように`DisplayContentKind`ごとに別々の値を持つ構造には**なっていない**。

**(2) 実装**（`DisplayCoordinator.swift`のみ）: 新規フィールド`validationTimestamp: Date?`・`validationSignature: [UInt8]`（スロット非キー——理由は直前の段落の通り、実体が1個しかないため。§6.4の`DisplaySlotState.shownAt`/`validatedSignature`フィールドは使わなかった——あれはスロットごとの値を前提にしており、今回の実体とは形が合わない）。新規`observeValidation(at:signature:)`がmain.swiftの`didSet`と同じ規約（`date`がnilのときは`validationSignature`を更新しない）で両方を更新。新規`isValidationTTLValid(now:ttl:currentSignature:isBusy:)`がmain.swift:4952-4956のガード4条件（スタンプ有・経過>ttl・signature変化・非busy）の否定を計算し、どれか1つでも崩れれば`true`（有効のまま）を返す。signature比較は**転記せず**`CaptureSource.signatureChanged(_:_:)`（CaptureSource.swift:406、同一モジュール内でアクセス可能・`private`ではない）を直接呼んでいる——§13.3のboundsDriftでは呼び出し側のprivateクロージャが抽出不能だったため式を書き写すしかなかったが、今回はその限界が無く、signature比較部分は転記ではなく実関数呼び出しによる正確な等価性を持つ。`isValidationTTLValid`は`DisplaySlot`引数を取らない——#3/#5と違い判定自体にスロット次元が無いための意図的な違いであり、見落としではない（コード内コメントにも明記）。呼び出し元の適用可否ゲート（`readingOverlayShown || readingPanelAutoShown`）はcoordinator側に持ち込まず、call site側に残したまま——§13.1/13.3が外側のゲート（`menuScreenActive`等）をcoordinator側に持ち込まなかったのと同じ切り分け。main.swiftは今回無改変。

**等価性の境界テスト**（`DisplayCoordinatorTests.swift`、4件追加）: `testValidationTTLValidMatchesInlineElapsedBoundary`が経過時間のちょうど15秒・直前(14.999)・直後(15.001)の境界を`>`（`>=`でない）演算子ごと確認、`testValidationTTLValidRespectsSignatureAndBusyGuards`がsignature不変／busyそれぞれ単独でもTTL経過後に有効を保つことを確認、`testValidationTTLValidWhenNeverStamped`がスタンプ無し（nil）は常に有効を確認、`testObserveValidationResetDoesNotClearSignature`がmain.swiftの`didSet`の非対称性（nil代入時はsignatureを更新しない）を固定。swift build／swift test: 210実行・19 skip・0失敗（同時に着地していた並行レーンのコミットbc81279が加えた分も含むため、#3時点の200からの単純な+4ではない——`git log`で確認済み）。

**等価性保証の程度（正直な注記）**: signature比較部分（`CaptureSource.signatureChanged`呼び出し）は実関数を直接呼んでいるため転記ではなく正確な等価性。一方、ガード4条件の組み合わせロジック自体（経過時間・busy・適用可否の順序と短絡）は main.swiftのガード文を読んで`isValidationTTLValid`として再実装したものであり、§13.3と同種の「転記式との一致」という限界を持つ——ただし今回の対象コードはprivateクロージャではなく1つの`if`文（main.swift:4952-4991）なので、§13.3より抽出・突き合わせの元になった式は特定しやすかった。

**main.swiftへの配線に必要な最小差分案**（今回は実施せず、案のみ記録。main.swiftは正確さ担当の編集権のため）:
1. `lastReadingValidationAt`への9箇所の`Date()`代入（main.swift:3321, 3527, 3545, 3890, 4769, 6044, 6063, 6242, 6244）それぞれの直後に
   `displayCoordinator.observeValidation(at: Date(), signature: (source as? CaptureSource)?.latestFullSignature ?? [])`
   を追加（9箇所、#5の1箇所・#3の複数箇所よりさらに多い）。2箇所の`nil`代入（main.swift:1519, 4990）にも
   `displayCoordinator.observeValidation(at: nil, signature: [])`を追加（9箇所と違いsignature引数は使われないため`[]`で足りる）。
2. main.swift:4952-4956のガードの`now.timeIntervalSince(validated) > 15 && screenChangedSinceReadingValidation() && !autoReadBusy`相当を
   `displayCoordinator.isValidationTTLValid(now: now, currentSignature: (source as? CaptureSource)?.latestFullSignature ?? [], isBusy: autoReadBusy)`
   の否定に差し替え、line 4986のログの`coordinator:`引数もそこから取る値に変える。
3. (1)(2)の後も`existing`側（`lastReadingValidationAt`自体や分岐・`clearReadingDisplay`呼び出し）は変更しない。

**未確認事項**: 実アプリでの実画面確認は未実施（起動禁止のため）。上記の配線案(1)(2)はコード上の計画であり、main.swiftへ実際に適用・実行してのデータ突き合わせは未実施。これで§3.2の5判定のうち4判定（screenKindDebounce/boundsDrift/validationTTL、および見送りと記録済みの#5の脚注分含む）の読み取り状態移行が済み、残るは`fingerprintMissCount`（依存6、最大）と`continuationOverlap`（依存4）の2判定——次回以降の課題として残す。

### 13.5 前提条件(1)の第四歩: continuationOverlapの読み取り状態の移行（2026-12-28（月）19:05再開）

§13.1の表で残っていた`continuationOverlap`（§3.2 #2）を移した。

**(1) 読む状態の棚卸し（再点検・file:line、鵜呑みにせず数え直し）**: `ReadingValidityJudgment.continuationOverlap`
（DisplayCoordinator.swift:216、コメントで既に「`maybeAutoRead`自身のjaccard/containmentによる継続判定」と明記済み）の
実体は`maybeAutoRead`内の2つの独立した`if`——book_hold（main.swift:3518-3521）とgrowth_hold（main.swift:3535-3539）。
呼び出し箇所（ログ出力箇所）は`grep`で数え直すと**2箇所のみ**（main.swift:3522, 3540）——§13.1時点の記載「依存4」は
呼び出し箇所数ではなく読む状態の個数のつもりだったが、その中身を今回実コードで数え直した結果、§13.1の表の記載自体が
誤っていたことが判明した:

| §13.1表の記載 | 実際に読まれているか | 判明した実態 |
|---|---|---|
| `autoReadShownTexts`（main.swift:429） | 読む（book_hold/growth_hold両方、main.swift:3521,3538-3539） | 正しい |
| `lastAutoReadFingerprint`（main.swift:1244） | **読まない** | 両ブランチとも`self.lastAutoReadFingerprint = fingerprint`という**書き込み**のみ（main.swift:3526,3544、ブランチが「継続」と判定した後の副作用スタンプ）。実際に読まれるのは同じ`maybeAutoRead`内だがこの2ブランチより後方、別の重複排除ゲート（main.swift:3633,3649、`fingerprintMatches`）——§1.2の表が「`lastAutoReadFingerprint`の読み手は`maybeAutoRead`自身の重複排除ゲート専用」と書いていた記述の方が正確で、continuationOverlapの依存ではなかった |
| `pendingAutoReadTexts` | **読まない** | `self.pendingAutoReadTexts = texts`という書き込みのみ（main.swift:3650、この2ブランチの**外側**、重複排除ゲートを通過した後の経路）。continuationOverlapの条件式のどこにも出現しない |
| jaccard 0.15/0.75・containment 0.8の3閾値 | 読む（リテラル） | 正しい（§13.1/13.3/13.4同様、個数には数えない） |

実際に読まれている状態は上記表で「読む」と確定した`autoReadShownTexts`に加え、表に載っていなかった以下の2つ:

| 状態 | file:line | 読まれる箇所 |
|---|---|---|
| `autoReadOverlayShown` | main.swift:1249宣言 | growth_hold（main.swift:3535）のみ |
| `readingPanelAutoShown` | main.swift:1252宣言 | growth_hold（main.swift:3535）のみ |
| `bookReader?.isVisible` | main.swift:423宣言（`BookReaderWindow?`、外部所有のプロパティ） | book_hold（3519）・growth_hold（3536-3537）両方 |

よって実際の依存状態は**4個**（`autoReadShownTexts`／`autoReadOverlayShown`／`readingPanelAutoShown`／`bookReader?.isVisible`）——
たまたま§13.1の「4」という個数自体は合っていたが、中身（`lastAutoReadFingerprint`/`pendingAutoReadTexts`の2つ）は誤りで、
正しい4個とは1個（`autoReadShownTexts`）しか重なっていない。`texts`（現在スキャンのreading text集合、main.swift:3509）と
`Self.isBookScreen(blocks)`は毎回のスキャン結果から計算される候補側の値であり、保持された状態ではないため依存に数えない
（§13.3のboundsDriftで`candidate: CGRect`を引数化したのと同じ切り分け）。

**実装**（`DisplayCoordinator.swift`のみ）: 新規フィールド`continuationShownTexts: Set<String>`・
`continuationOverlayShown: Bool`・`continuationPanelAutoShown: Bool`（§6.4の`DisplaySlotState`は使わなかった——
validationTTLと同じ理由で、この3つの実体はcontentKind別ではなくAppDelegate全体で共有の単一値のため）。新規
`observeContinuationShownTexts(_:overlayShown:panelAutoShown:)`が3つをまとめてミラーする。新規
`isContinuationOverlapValid(texts:isBookScreen:bookReaderVisible:)`がbook_hold/growth_hold両方の条件式を再現し、
どちらかが成立すれば`true`を返す。`bookReader?.isVisible`はミラーせず引数で受け取る——coordinatorは
`BookReaderWindow`への参照を持たないため（validationTTLが`CaptureSource.signatureChanged`を直接呼んだのとは違い、
こちらは呼び出し元がその場で読んだブール値を渡すしかない形）。jaccard/containmentの集合演算部分は`AppDelegate.jaccard`/
`AppDelegate.containment`（main.swift:929,934、`private`ではなく同一モジュールから呼べる）を直接呼んでおり、
validationTTLの`CaptureSource.signatureChanged`と同じく転記ではなく正確な等価性を持つ。`isContinuationOverlapValid`は
`DisplaySlot`引数を取らない——validationTTLと同じ理由（3状態がcontentKind別ではなく単一共有値のため）。main.swift・
CaptureSource.swift・辞書系は無改変。

**等価性の境界テスト**（`DisplayCoordinatorTests.swift`、5件追加）:
`testContinuationOverlapValidMatchesBookHoldJaccardBoundary`がbook_holdのjaccard 0.15バーを挟む2点
（1/7≈0.1429は未満・1/6≈0.1667は以上、整数集合では0.15ちょうどは作れないため挟み撃ちで代替、コード内コメントに明記）を
`AppDelegate.jaccard`を直接呼ぶ`inlineValid`と突き合わせ。`testContinuationOverlapBookHoldRequiresEveryGate`が
book_holdの4ゲート（isBookScreen・bookReaderVisible・非空shown・jaccard）のうちどれか1つが欠けるとjaccard自体が
1.0でも無効になることを確認。`testContinuationOverlapValidMatchesGrowthHoldThresholds`がgrowth_holdのjaccard 0.75
バーちょうど（3/4）・containment 0.8バー超え（4/4、jaccardは4/6≈0.667で単独では未達）・両方未達の3点を
`inlineValid`と突き合わせ。`testContinuationOverlapGrowthHoldRequiresFlagAndSuppressesForUnseenBook`が
`autoReadOverlayShown || readingPanelAutoShown`のどちらも立っていなければ無効になること、book画面で
readerが見えていない場合に抑制されること（抑制条件`!(isBookScreen && !bookReaderVisible)`の境界）を確認。
swift build／swift test: 216実行・19 skip・0失敗（#4時点の210から+6、新規5件＋testIsStillValidEchoesVerdictForEveryJudgment
が参照するジャッジメント列挙に変更は無いため既存テストへの影響なし）。

**等価性保証の程度（正直な注記）**: jaccard/containmentの集合演算部分（`AppDelegate.jaccard`/`AppDelegate.containment`
呼び出し）は実関数を直接呼んでいるため転記ではなく正確な等価性。一方、2つの`if`の条件構造自体（どのゲートとどの閾値を
どう`&&`/`||`で組み合わせるか、既に読む状態の表で確定した`autoReadShownTexts`/`autoReadOverlayShown`/
`readingPanelAutoShown`/`bookReader?.isVisible`の4つをどう配線するか）は main.swiftの該当2つの`if`文を読んで
`isContinuationOverlapValid`として再実装したものであり、§13.3/13.4と同種の「転記式との一致」という限界を持つ——
対象コードは複数行にまたがる2つの`if`文（コメント含め8行×2）で、validationTTLの単一`if`文より長いため、この種の
転記リスクはこれまでの4判定の中で最も高い（境界テストは4ゲート×2ブランチの組み合わせを個別に確認しているが、
2つの`if`全体を実行して突き合わせる手段がない制約自体はこれまでと同じ）。

**main.swiftへの配線に必要な最小差分案**（今回は実施せず、案のみ記録。main.swiftは正確さ担当の編集権のため）:
1. `autoReadShownTexts`への5箇所の代入（main.swift:3897, 6043, 6243, 6301, 6316）それぞれの直後に
   `displayCoordinator.observeContinuationShownTexts(autoReadShownTexts, overlayShown: autoReadOverlayShown,
   panelAutoShown: readingPanelAutoShown)`を追加——他の2フィールドも同時に変わり得るため3つまとめて毎回渡す形。
   `autoReadOverlayShown`への4箇所（main.swift:3858, 4822, 6299, 6315）・`readingPanelAutoShown`への6箇所
   （main.swift:1529, 2044, 3855, 4816, 6300, 6313）の代入直後にも同じ呼び出しを追加——これでscreenKindDebounce
   （1箇所）・boundsDrift（3箇所）・validationTTL（11箇所）よりさらに多い、計15箇所の書き込み側配線が必要になる
   （3つのうちどれが変わっても3つまとめて渡すため、書き込み箇所の単純な合計=15）。
2. book_hold（main.swift:3518-3521）の条件式を`displayCoordinator.isContinuationOverlapValid(texts: texts,
   isBookScreen: Self.isBookScreen(blocks), bookReaderVisible: self.bookReader?.isVisible ?? false)`に、
   growth_hold（main.swift:3535-3539）も同じ呼び出しに差し替え——2つの`if`が同じ関数呼び出しに統合されるため、
   呼び出し側では「book_holdとして真になったか、growth_holdとして真になったか」の区別が失われる。現状のログ
   （`slot: "auto_read_book_hold"` / `"auto_read_growth_hold"`、main.swift:3523,3541）が区別を使っているなら、
   配線後も区別を残すには`isContinuationOverlapValid`を2つの小さい関数（`isBookHoldValid`/`isGrowthHoldValid`）に
   分けるか、呼び出し側に「どちらのブランチで真になったか」を返す形に変える必要がある——今回は未実施、次回配線時の
   検討事項として記録。
3. (1)(2)の後も`existing`側（2つの`if`自体・後続の`lastAutoReadFingerprint`/`lastReadingValidationAt`代入）は変更しない。

**未確認事項**: 実アプリでの実画面確認は未実施（起動禁止のため）。上記の配線案(1)(2)はコード上の計画であり、
main.swiftへ実際に適用・実行してのデータ突き合わせは未実施。境界テストは`AppDelegate.jaccard`/`AppDelegate.containment`
という実関数を直接呼んでいる点はvalidationTTLと同じ強い保証だが、2つの`if`文の条件構造自体は転記式との一致に留まる
（上記「等価性保証の程度」参照）。これで§3.2の5判定のうち5判定全て（screenKindDebounce/boundsDrift/validationTTL/
continuationOverlap、および見送り済みの#5の脚注分）の読み取り状態移行が完了——残るのは`fingerprintMissCount`
（依存6、最大、§13.1表のまま未着手）の1判定のみ。前提条件(1)全体の完了にはこれも必要。配線（前提条件(2)）・
実アプリでの突き合わせ（前提条件(3)）はいずれも未着手のまま。
