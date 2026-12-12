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
| `OPENAI_REASONING_EFFORT` | `low` | 推論の深さ（`none` / `low` / `medium` / `high`）。推論モデルのときだけ使う。`minimal`・`xhigh`・`max` は受け付けず `low` に戻す |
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

### 公式ページとの照合（2026-12-03 更新、実 API は呼んでいない）
出典: [Deprecations](https://developers.openai.com/api/docs/deprecations) / [gpt-6-luna](https://developers.openai.com/api/docs/models/gpt-6-luna) / [gpt-transcribe](https://developers.openai.com/api/docs/models/gpt-transcribe) / [gpt-4o-mini](https://developers.openai.com/api/docs/models/gpt-4o-mini) / [whisper-1](https://developers.openai.com/api/docs/models/whisper-1)

| | 今 | 後継 |
|---|---|---|
| チャット | gpt-4o-mini: 入力 $0.15 / 出力 $0.60（1M トークン）、出力上限 16,384 | gpt-6-luna: 入力 $0.10 / キャッシュ $0.01 / 出力 $0.50、出力上限 128,000、Chat Completions 対応、structured outputs 対応 |
| 書き起こし | whisper-1: $0.006 / 分 | gpt-transcribe: $0.0045 / 分（約25%安い）、`/v1/audio/transcriptions` 対応 |

- 確認済み: 終了日は gpt-4o-mini-2024-07-18 が 2027-01-14（後継 gpt-6-luna）、whisper-1 が 2027-02-26（後継 gpt-transcribe か gpt-live-transcribe）。gpt-6-luna・gpt-transcribe・gpt-image-2.6-flare は終了予定に載っていない
- 確認済み: gpt-6-luna の `reasoning_effort` は none / low / medium（既定）/ high / xhigh / max。`minimal` は無いので、コードは受け付けない（2026-12-03 修正）
- 注意: 推論トークンは出力料金で数える。単価は安くても、推論が長いと 1回あたりは gpt-4o-mini より高くなりうる → 比較テストの「1000回あたり」で判断する
- 未確認（ページに記載なし）: gpt-6-luna の `response_format: json_object`（structured outputs は対応と記載）、gpt-6-luna での temperature の扱い、gpt-transcribe の `response_format: "json"` と `language` の扱い。開発環境の比較テスト（承認後）で最初に確かめる
- 未確認: 別名 `gpt-4o-mini`（日付なし）の終了日は表に無い。中身が 2024-07-18 版なので、同じ 2027-01-14 に止まる前提で動く

### 終了日の見張り（API は呼ばない）
- `bin/rails ai:model_status` で、今のモデル・終了日・残り日数・後継を表示（本番でも安全）
- 起動のたびに、終了 45日前から `[ai_model] ... 提供終了します（あと N日）` を WARN で出す（Render › Logs で `[ai_model]` を検索）。2026-12-03 時点で gpt-4o-mini が対象
- 終了日は `OpenAiModels::SHUTDOWN_SCHEDULE`。公式に新しい日付が出たらここに足す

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
| luna で `api_error error_class=Faraday::BadRequestError` がすぐ出る | JSON モード（`json_object`）を受け付けない可能性 | `OPENAI_CHAT_RESPONSE_FORMAT=json_schema`（Structured Outputs に切替。6章） |
| `category=refusal` | Structured Outputs でモデルが答えを断った | 件数を見る。続くならプロンプトを見直す（断りの文はログに出さない） |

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

## 6. 出力の形（JSON モード / Structured Outputs）

一行要約: **luna で JSON モードが通らなかったら、環境変数を1つ足すだけで「項目まで決めた JSON」に切り替えられる。**

| `OPENAI_CHAT_RESPONSE_FORMAT` | 送る `response_format` | いつ使う |
|---|---|---|
| 未設定 / `json_object`（既定） | `{ type: "json_object" }` | 今まで（gpt-4o-mini）どおり |
| `json_schema` | `{ type: "json_schema", json_schema: { name:, strict: true, schema: } }` | luna が JSON モードを受け付けなかったとき、または比較テストで崩れが多いとき |

- 形は `OpenAiModels::Schemas`（夢と音声の分析 = `analysis` と `emotion_tags`、月のまとめ = `summary`）。プロンプトで頼んでいる形と同じ。
- 公式（2026-12-04 確認）: gpt-6-luna のモデルページは Structured Outputs を「対応」と明記。JSON モードは Structured Outputs ガイドに「gpt-4o 系と対応する GPT-5 系」とだけあり、luna の記載は無い。ガイドは Structured Outputs を勧めている。
- 比較テストでは `OPENAI_CHAT_RESPONSE_FORMAT=json_schema` を付けた回も1回は流し、両方の JSON OK 率を見る。
- 書き起こし（gpt-transcribe）: ruby-openai は配列を multipart の `languages[]=ja` として送る（OpenAI の `include[]` と同じ書き方）。`language` と `languages` は同時に送らない（公式の移行ガイド）。返事の `languages` が空配列でも本文があれば成功として扱う。
- usage の名前はモデルで違う（チャット: prompt/completion_tokens、gpt-transcribe: input/output_tokens、whisper-1: seconds）。`[ai_usage]` では同じ欄にそろえ、whisper-1 は `audio_seconds=` を付ける。
- モックの確認: `bundle exec rspec spec/services/openai_model_migration_spec.rb`（本物の ruby-openai＋Faraday のテスト用アダプタで、送る中身と応答の扱いを確かめる。OpenAI にはつながない）
