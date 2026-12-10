# 外部からの課題の取り込み

大学のポータルなど River の外で集めた課題を、利用者本人の権限で River に登録するための入口。
マイグレーションは `supabase/migrations/20261211120000_external_import.sql`。

## しくみ

- 利用者は設定の取り込みタブで個人トークンを作る。トークンは `rvt_` と64桁の16進数で、作った直後に一度だけ表示される。River に残るのは sha256 のハッシュと先頭12文字だけ
- 取り込みの道具は anon キーとトークンで `import_list_lectures` と `import_upsert_tasks` を呼ぶ。セッションもパスワードも要らない
- RPC の中ではトークンの持ち主が本人になる。`auth.uid()` もその人を返すので、操作履歴と通知は画面から操作したときと同じ形で残る
- できることは画面と同じ範囲にとどめる
  - 本人が参加中の講義の課題を追加・更新する
  - 本人の状態を todo か in_progress から submitted にする
  - 削除、講義の設定、参加者、ほかの人の状態には触れない
- 利用停止中の人、取り消したトークン、期限切れのトークンは使えない。有効なトークンは1人5個まで、1回に送れる課題は200件まで

## 表と列

| 対象 | 内容 |
| --- | --- |
| `lecture_tasks.external_source` | 取り込み元の名前。英小文字・数字・`_`・`-` で32文字まで。例 `kitnavi` |
| `lecture_tasks.external_id` | 取り込み元での課題の ID。200文字まで |
| 索引 `lecture_tasks_external_idx` | `lecture_id, external_source, external_id` で一意。削除した課題も含む |
| `import_tokens` | 個人トークン。RLS でクライアントからは読み書きできない |

## RPC

### 画面から使う（ログインが要る）

| 関数 | 説明 |
| --- | --- |
| `create_import_token(p_name, p_expires_in_days)` | トークンを作る。`p_expires_in_days` は1〜366か null で期限なし。戻り値の `token` が平文 |
| `list_import_tokens()` | 自分のトークンの一覧。ハッシュは返さない |
| `revoke_import_token(p_id)` | トークンを取り消す |

### 取り込みの道具から使う（anon キーとトークン）

`import_list_lectures(p_token)` は本人が参加中の講義を返す。列は `id, title, year, term, professor`。

`import_upsert_tasks(p_token, p_source, p_items, p_dry_run)` は課題をまとめて登録・更新する。`p_items` は次のオブジェクトの配列。

| キー | 説明 |
| --- | --- |
| `lecture_id` | 必須。本人が参加中の講義 |
| `external_id` | 必須。講義ごとに一意 |
| `title`, `due_date`, `due_time`, `start_date`, `description`, `url` | 共有項目。作るときは `title` と `due_date` が必須。`due_time` は `HH:MM`。既にある課題は、渡したキーのうち値が違うものだけを更新する |
| `submitted` | true なら本人の状態を提出済みにする。done と submitted は変えない |
| `only_existing` | true なら新しく作らない |
| `match_title` | false なら名前での照合をしない。既定は true |
| `claim_task_id` | 外部 ID なしで作った自分の課題を引き継ぐときの課題の id |

1件ずつ次の順で処理する。

1. 外部 ID が一致する課題があれば更新する（`updated` か `unchanged`）。削除済みなら何もしない（`deleted`）
2. なければ `claim_task_id` の課題に外部 ID を付けて引き継ぐ（`claimed`）。本人が作った外部 ID のない課題に限る
3. なければ同じ講義で名前が同じ課題を探し、共有項目は変えずに結びつける（`matched`）。手で入れた課題と重複させないため
4. それでもなければ作る（`created`）。`only_existing` なら作らない（`not_found`）

`p_dry_run` を true にすると最後まで処理して結果だけを返し、変更はすべて取り消す。

戻り値は item と同じ順の配列。

```json
[
  {
    "external_id": "C014012004|レポート5|2026-12-08 17:20",
    "result": "updated",
    "task_id": "…",
    "title": "レポート5",
    "due_date": "2026-12-22",
    "due_time": "23:59",
    "start_date": "2026-12-08",
    "deleted": false,
    "status": "todo",
    "changed": ["due_date"],
    "before": { "due_date": "2026-12-20" },
    "submitted": false
  },
  { "external_id": "…", "result": "error", "error": "not a participant of this lecture" }
]
```

1件の失敗は `result: "error"` になり、その item の変更だけが取り消される。トークンが無効なときや `p_items` が配列でないときは、呼び出し全体がエラーになる。

### 呼び出し例

```sh
curl "$SUPABASE_URL/rest/v1/rpc/import_upsert_tasks" \
  -H "apikey: $SUPABASE_ANON_KEY" -H "Authorization: Bearer $SUPABASE_ANON_KEY" \
  -H "Content-Type: application/json" \
  -d '{"p_token": "'"$RIVER_IMPORT_TOKEN"'", "p_source": "kitnavi", "p_dry_run": true,
       "p_items": [{"lecture_id": "…", "external_id": "…", "title": "レポート5",
                    "due_date": "2026-12-22", "due_time": "23:59"}]}'
```

トークンはパスワードと同じように扱う。ファイルに平文で置かず、OS の資格情報の保管場所などで守る。
