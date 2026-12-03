# AI モデル切り替えと復旧の手順（ランブック）

一行要約: **モデルは Render の環境変数だけで切り替え・巻き戻しできる。コードのデプロイは要らない。**

| 今 | 終了日（OpenAI 公式 Deprecations） | 後継 | 使っている機能 |
|---|---|---|---|
| `gpt-4o-mini` | 2027-01-14 | `gpt-6-luna`（推論モデル） | 夢の分析・月のまとめ・音声の分析 |
| `whisper-1` | 2027-02-26 | `gpt-transcribe` | 音声の書き起こし |

## 1. 環境変数

| 変数 | 既定 | 意味 |
|---|---|---|
| `OPENAI_CHAT_MODEL` | `gpt-4o-mini` | チャットのモデル。`gpt-6-luna` にすると推論モデル用の引数に自動で変わる |
| `OPENAI_REASONING_EFFORT` | `low` | 推論の深さ（`none` / `minimal` / `low` / `medium` / `high`）。推論モデルのときだけ使う |
| `OPENAI_MAX_COMPLETION_TOKENS` | `2000` | 推論モデルの出力枠（推論トークン＋本文）。200〜16000 |
| `OPENAI_TRANSCRIBE_MODEL` | `whisper-1` | 書き起こしのモデル。`gpt-transcribe` にすると `languages: ["ja"]` で送る |

打ち間違い（空白・記号入り）や範囲外の値は、既定値に戻して使う（`backend/app/services/open_ai_models.rb`）。

### モデルで変わる引数（コードが自動で切り替える）
| | 従来（gpt-4o-mini） | 推論モデル（gpt-6-luna など） |
|---|---|---|
| 出力の上限 | `max_tokens`（600 / 400） | `max_completion_tokens`（既定 2000。推論トークンもここから使う） |
| 揺らぎ | `temperature` 0.7 / 0.8 | 送らない |
| 推論の深さ | なし | `reasoning_effort`（既定 low） |
| JSON | `response_format: json_object` | 同じ |

| | whisper-1 | gpt-transcribe |
|---|---|---|
| 言語 | `language: "ja"` | `languages: ["ja"]`（`language` は送らない） |
| 形式 | `response_format: "json"` | 同じ |

### 公式ページとの照合（2026-11-30、実 API は呼んでいない）
- 確認済み: `max_tokens` は非推奨で `max_completion_tokens` が後継。gpt-6-luna の `reasoning_effort` は none / low / medium（既定）/ high / xhigh / max。`languages` は gpt-transcribe 用の配列
- 注意: 汎用の一覧にある `minimal` は gpt-6-luna のページに無い。`OPENAI_REASONING_EFFORT=minimal` は設定しない（既定の low を使う）
- 未確認（ページに記載なし）: gpt-6-luna の `response_format: json_object`、推論モデルでの temperature の扱い、gpt-transcribe の `response_format: "json"`。開発環境の比較テスト（承認後）で最初に確かめる。失敗したら 4. 復旧 の手順で戻す

## 2. 切り替える前（開発環境）

1. **比較テスト**（OpenAI を実際に呼ぶ＝少額の課金。本人の承認後に）
   ```bash
   CONFIRM=yes MODELS=gpt-4o-mini,gpt-6-luna EFFORTS=none,low RUNS=10 bin/rails ai:compare_models
   ```
   合成の夢 10本で、モデル×推論の深さごとに「JSON として読めた回数・本文が空の回数・平均トークン・秒数（中央値と最大）・1000回あたりの概算ドル」を表で出す。夢の文や分析文は出さない。
2. **合格ライン**
   | 観点 | 合格 |
   |---|---|
   | JSON | 10/10 回読める（`analysis` と `emotion_tags` がある） |
   | 本文が空 | 0 回（1回でも出たら `OPENAI_MAX_COMPLETION_TOKENS` を上げるか、effort を下げる） |
   | 速さ | 秒の中央値が gpt-4o-mini の 1.5 倍以内 |
   | 費用 | 1000回あたりの概算が gpt-4o-mini 以下か、差を本人が了承 |
   | 質 | 本人が 5本を読み比べて、トーンが崩れていない |
3. `effort=none` がエラーになるモデルなら、`low` を使う（既定は `low`）。
4. 書き起こしは開発環境で `OPENAI_TRANSCRIBE_MODEL=gpt-transcribe` にして、合成の日本語音声で 1〜3 回録音して確かめる。

## 3. 本番で切り替える（本人が行う）

1. Render › backend › Environment で `OPENAI_CHAT_MODEL=gpt-6-luna` を追加 → 保存（自動で再起動）
2. 夢を 1つ分析して、結果が出ることを確かめる
3. Render › backend › Logs で `[ai_usage]` を検索。`model=gpt-6-luna`、`finish_reason=stop`、`reasoning_tokens` と `duration_ms` を見る
4. `[ai_error]` を検索。`category=truncated` が出ていたら、本文が空で終わっている → 4 の手順へ
5. 1日後に `bin/rails "usage:report[YYYY-MM]"` で回数を確認し、OpenAI の Usage 画面で費用を確かめる

書き起こし（`OPENAI_TRANSCRIBE_MODEL=gpt-transcribe`）は、2027-02-26 より前に同じ手順で切り替える。

## 4. 復旧（うまく動かないとき）

| 症状（ログ） | 原因の見込み | 対処 |
|---|---|---|
| `[ai_error] ... category=truncated` が続く | 推論で枠を使い切った | `OPENAI_MAX_COMPLETION_TOKENS=4000`、または `OPENAI_REASONING_EFFORT=none` |
| `[ai_error] ... category=api_error error_class=Faraday::BadRequestError` | 引数が合わない／モデル名の誤り | まず `OPENAI_CHAT_MODEL` を削除（＝ gpt-4o-mini に戻る。**2027-01-14 まで**） |
| `category=api_error error_class=Faraday::ResourceNotFound` | モデルが終了・名前違い | 同上。1/14 以降は別の後継候補（公式 Deprecations を確認）を入れる |
| `category=timeout` が増えた | 推論が遅い | `OPENAI_REASONING_EFFORT` を下げる |
| `category=invalid_json` が増えた | JSON が崩れる | effort を上げる／`gpt-4o-mini` に戻して調査 |

- **巻き戻し**: 環境変数を消す（または元の値に戻す）だけ。保存で再起動され、次の要求から元のモデルになる。
- **2027-01-14 以降は gpt-4o-mini に戻せない**。それまでに gpt-6-luna で 1週間以上動かしておく。
- 失敗した分析は、夢の分析なら利用者がもう一度押せばやり直せる。音声は、3回とも失敗すると枠を返す（時間切れのときは結果不明として返さない）。

## 5. 費用と速度を見る

`[ai_usage]` の1行（中身は出ない）:
```
[ai_usage] feature=dream_analysis model=gpt-6-luna prompt_tokens=812 completion_tokens=240 reasoning_tokens=96 duration_ms=1830 finish_reason=stop
```
- 費用 ≒ prompt_tokens × 入力単価 ＋ completion_tokens × 出力単価（推論トークンは completion_tokens に含まれる。OpenAI の一般的な数え方で、gpt-6-luna のページには明記がないので比較テストの usage で確かめる）
- 公式（2026-11-30 時点）: gpt-6-luna 入力 $0.10 / 出力 $0.50（100万トークンあたり）、gpt-transcribe $0.0045/分
