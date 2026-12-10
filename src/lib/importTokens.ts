import { supabase } from './supabase'
import { toMessage } from './errors'

/**
 * 外部からの課題の取り込みに使う個人トークン。
 * River に保存されるのはハッシュだけで、トークンそのものは作ったときに一度だけ受け取れる。
 * 取り込みの道具は、このトークンを付けて import_list_lectures / import_upsert_tasks を呼ぶ
 * （supabase/migrations/20261211120000_external_import.sql、使い方は docs/external-import.md）
 */
export interface ImportToken {
  id: string
  name: string
  /** 見分けるための先頭部分。これだけでは使えない */
  token_prefix: string
  created_at: string
  last_used_at: string | null
  expires_at: string | null
  revoked_at: string | null
}

export interface CreatedImportToken {
  id: string
  name: string
  token_prefix: string
  created_at: string
  expires_at: string | null
  /** トークンそのもの。画面を閉じると二度と表示できない */
  token: string
}

export const IMPORT_TOKEN_NAME_MAX = 50
/** 有効なトークンを同時に持てる数（DB の limit_import_tokens_per_user と同じ） */
export const IMPORT_TOKEN_LIMIT = 5

async function call<T>(fn: string, args: Record<string, unknown> = {}): Promise<T> {
  const { data, error } = await supabase.rpc(fn, args)
  if (error) throw new Error(toMessage(error))
  return data as T
}

/** 自分のトークンの一覧。取り消したものも含む */
export function listImportTokens(): Promise<ImportToken[]> {
  return call<ImportToken[]>('list_import_tokens').then(rows => rows ?? [])
}

/** トークンを作る。expiresInDays が null なら期限なし */
export async function createImportToken(name: string, expiresInDays: number | null): Promise<CreatedImportToken> {
  const rows = await call<CreatedImportToken[]>('create_import_token', {
    p_name: name,
    p_expires_in_days: expiresInDays,
  })
  if (!rows?.[0]) throw new Error('トークンを作れませんでした')
  return rows[0]
}

/** トークンを取り消す。取り消したトークンは二度と使えない */
export function revokeImportToken(id: string): Promise<void> {
  return call<void>('revoke_import_token', { p_id: id })
}

export function isTokenExpired(t: Pick<ImportToken, 'expires_at'>, now = Date.now()): boolean {
  return t.expires_at !== null && new Date(t.expires_at).getTime() <= now
}
