# 未翻訳英語の表示漏れ監査 (2026-12-28, 正確さ担当)

HEAD: c8de553 (監査時点、本ドキュメント作成時に追加コミットなし)

## 目的

「翻訳できなかった行は英語のまま表示しない」という既存ルール（addendum 34:
"a line that never became Japanese is not shown"）に反して、未翻訳の英語が
表示へ漏れる経路がないかの監査。翻訳失敗・空結果・タイムアウト・部分失敗
（多行中一部のみ成功）の各経路で、表示へ渡る文字列が何になるかを file:line
で列挙する。実機・実モデルでの検証はしていない（モデルサーバー起動禁止の
指示のため、すべて静的読解によるコード追跡）。

## 結論

**新規の表示漏れは見つからず、修正は行っていない。** 既存の防御層（下記）が
すべての経路を塞いでいることをコード追跡で確認した。唯一の既知の例外は
addendum 7 の「行内の一部単語だけ英語が残る」ケースで、これは既存ドキュメント
で意図的に許容されている挙動であり、今回のルール（行全体が英語のまま出る
ことの禁止）の対象ではないと判断し、手を加えていない。

## 経路 1: 字幕パイプライン (main.swift processNextTranslation 系)

- `main.swift:1973` — `self.translator.translate(job.text)` を呼ぶ。
  失敗時は必ず `throw`（`PlamoTranslator.swift` 側で全ロジックが
  `coversAllLines` 経由の `containsJapanese` 判定を通らない限り正常
  復帰しない。詳細は経路3参照）。
- `main.swift:1975-1978` — 呼び出し失敗は `catch` へ。`rawTranslation` に
  英語原文が代入されることはない（変数は `let` で、成功時のみ束縛）。
- `main.swift:2012-2037` — 成功時のみ `translation` を構築し
  `self.overlay?.show(translation, ...)` で表示。この時点で
  `rawTranslation` は後述する翻訳器の保証によりすでに日本語を含む。
- `main.swift:2071-2141` (catch ブロック) — 失敗種別ごとに分岐:
  - `CancellationError` → 何も表示せず再試行もしない (2085-2089)。
  - `TranslationError.garbageInput` → `discardedLines` に加算、表示しない
    (2093-2101)。
  - その他（タイムアウト/HTTP失敗/`untranslatedOutput`/`incompleteTranslation`
    等）→ `job.attempt` に応じて再試行キューへ (2118-2122)、再試行上限後は
    `failedLines` に加算し **英語原文は一切 `overlay?.show` に渡らない**
    (2123-2137)。addendum 34 のコメント (2125-2131) が明示的にこの設計
    を確認している:「（英語のまま）フォールバックは廃止、前回訳のまま保持」。
- `OverlayWindow.swift:33-47` (`show`) / `OverlayWindow.swift:90-91`
  (`TranslationView.draw`) — 渡された文字列をそのまま描画。空文字列は
  描画されない。ソースとの一致チェックは無いが、経路3の保証により
  `translation` が英語原文と完全一致することは構造上起きない
  （`coversAllLines` が全行で `containsJapanese` を要求するため）。

**空結果/タイムアウト/部分失敗（多行一部成功）はすべてこの catch 経路に
合流し、表示されるのは「成功した行の集合」のみ。未成功行は
`onFailedLine`/`onDiscardedLine` でログに回り、画面には出ない。**

## 経路 2: リーディングモード（本/雑誌/電話/メニュー/ゲームプレイチップ）

中心関数 `translateReadingBlock` (`main.swift:5728-5822`) は失敗時に
**空文字列 `""` を返す契約**（原文を返すことはない）:

- `main.swift:5751-5759` — `gatedTranslate(...) ?? ""` (whole 経路) /
  `translateReadingBlockUncached` (通常経路)。
- `main.swift:5765-5774` — 結果が空なら Gemma 救済を一度試す
  (`reading_gemma_rescue` ログ)。
- `main.swift:5796-5805` — book/poster whole チャンクが空なら Plamo 強制
  救済を一度試す (`reading_whole_plamo_rescue` ログ)。
- 救済後も空なら `result` は空文字列のまま `readingCache` に格納・返却
  (5811-5821)。

`translateReadingBlockUncached` (`main.swift:6567-6770`) 内部:

- `main.swift:6678-6684` — `try? await translator.translate(...)`。
  失敗 (`nil`) 時は `translatedRest` が空配列のまま。
- `main.swift:6691-6721` — 件数不一致（=一部失敗）を検出し行ごとに
  `gatedTranslate` で再試行。失敗した行は `perLine.append("")` で
  空文字列（**原文ではない**）。
- `main.swift:6724-6757` — 各行を `readingLineOutput` (7076-7081) に通す。
  `readingLineOutput` は空文字列を `nil` に変換して除外する。
- `main.swift:6745-6749` — スタンドアロンラベルが英語のまま返った場合
  Gemma (`translateUILabel`) で再試行。失敗時は `translation` が
  直前の値のまま次へ進むが、**現行の `coversAllLines` が全行で
  `containsJapanese` を要求する**ため、ここに到達する `translation` が
  日本語を一切含まない完全な英語になるケースは経路3の保証上原理的に
  再現できないことを確認した（下記「経路3」参照）。この防御コードは
  `coversAllLines` が行数だけを見ていた旧版への備えで、現行実装では
  到達しない防御的コードと判断（display-core-inventory.md の H2 事例
  同様、「無害」と決めつけず `containsJapanese` の実装 (PlamoTranslator.swift
  :1147-1166) を実際に読んで確認した）。

表示直前の最終防御（二重）:

- `ReadingPanel.swift:128-132` (`panelBlocks`) — `translation.isEmpty` or
  `translation == source` を弾く。`CoverPlates.Input`/`PhonePlates.Input`
  を作る**全3箇所** (`main.swift:5968-5973`, `6406-6434`, `6510-6514`)
  はすべてこの `panelBlocks` を経由してから Input を構築しており、
  バイパスは無い（grep で `CoverPlates.Input(` の全出現箇所を確認済み）。
- `ReadingOverlay.swift:98-112` (`show(blocks:)`, ゲームプレイチップ用) —
  `translation.isEmpty` or `translation == source` を最終行で弾く。
  `main.swift:6480-6504` (gameplay チップ経路) の `chipBlocks`
  (`main.swift:6551-6565`) 自体は原文の見た目だけで判定しソースと訳文の
  一致チェックはしていないが、その出力は必ずこの `show(blocks:)` を通る
  ため、空/原文一致の訳は最終的に弾かれる。
- `main.swift:6390-6399` (`presentReading` 冒頭の `isGarbageTranslation`
  フィルタ) — 全経路共通で最初に通過する。`main.swift:6350-6384` の
  実装は短い（≤8文字）全角ラテン文字列や4語以上のラテン語のみを garbage
  と判定し、1〜3語の短い英語（小文字含む）は garbage と判定しない設計
  だが、これは addendum 38 のコメント通り「地名・ブランド名等、日本語訳
  が無いことが正しい短い固有名詞を通す」ための意図的な緩さであり、
  `translateReadingBlock` が実際にそうした非日本語文字列を返しうるのは
  価格/日付/ハンドル名等の**意図的に原文のまま保持する**トークン
  (`main.swift:6610-6618` の `priceOnly` 等) のみであることを確認した。
  これらは「翻訳できなかった行」ではなく「翻訳不要として設計上保持される
  トークン」であり、本監査の対象ルール外。

- `main.swift:6226-6235` (message-card ヘッダー) — `nameJP ?? header.text`
  で、既知キャラクター名辞書に無い名前は原文のまま `translation` に
  代入される。一見漏れに見えるが、この結果は必ず
  `presentReading` → `panelBlocks` を通る経路
  (`main.swift:6238` → `6509-6513`) で `translation == source` として
  弾かれることを確認済み（上記 `panelBlocks` 防御と同一）。

- `main.swift:6284-6287` (`showPhone`) — `phoneMemory[item.key]` から
  訳文を取得。書き込み元は `main.swift:6132-6133` の一箇所のみで、
  空文字列でない場合にしか書き込まれない（`main.swift:6122-6126`）ため、
  原文が `phoneMemory` に入ることは無い。

## 経路 3: 翻訳器コア (PlamoTranslator.swift) の保証

`translate(_:)` が例外を投げずに返す文字列は、以下のいずれかの経路でのみ
生成され、すべて「対象行ごとに `containsJapanese` が真」であることを
`coversAllLines` (`PlamoTranslator.swift:1147-1166`, 1153行目で
`guard containsJapanese(target), ...`) が強制している:

- 複数行一括成功 (587-601行): `coversAllLines(combined, inputLines)` を
  通過した場合のみ返す。
- 単一行成功 (`attemptLine`, 696-704行): 同じ `coversAllLines` を通す。
- 行ごとの修復成功 (`translateBySentences`, 710-722行;
  文の分割・再結合): 内部で `translateLineWithFallback` → `attemptLine`
  を再帰的に使うため同じ保証を継承。
- `whole: true` (book/poster) 経路 (556-586行): 独自に
  `!cleaned.isEmpty, containsJapanese(cleaned), !containsForeignScript(cleaned)`
  を明示チェック (566行)。

**唯一の既知の例外（addendum 7, 589-601行）**: 複数行一括成功の直後、
`leftoverEnglish` で行内に残った英単語を検出した場合、`plainPrompト`
で一度だけ再試行し、改善しなければ**残存英単語入りの `combined` を
そのまま返す** (601行)。これは行全体が英語のまま、ではなく「概ね
日本語化された行の中に英単語が数語残る」部分的な劣化であり、
`translation_leftover_english` としてログ済みで既存設計として許容
されている（598-601行のコメント参照）。本監査のルール
「行が英語のまま表示されない」の文言上の対象（行全体の未翻訳）とは
性質が異なると判断し、`PlamoTranslator.swift` の変更はしていない
（変更禁止ファイルではないが、字幕・リーディング両経路に影響する
中核ロジックであり、今回のタスクのスコープ外と判断）。

## テスト境界の追加について

今回は新規の表示漏れが見つからなかったため、境界テストの追加はしていない。
前回 (c8de553) 追加した `shouldUseCachedReadingBlock` の境界テストは
既存のまま。

## 未確認事項

- 実機・実モデルでのライブ確認は一切していない（起動・再起動禁止の指示
  のため）。上記はすべて静的読解による追跡であり、`addPlates` /
  `showPhone` / `presentReading` の相互作用など、実際のゲーム画面でしか
  再現しない OCR 由来の入力パターンまでは検証していない。
- `main.swift:6745-6749` の防御コードが「現行実装では到達しない」という
  判断はコード読解によるもので、ユニットテストでの反証は行っていない。
