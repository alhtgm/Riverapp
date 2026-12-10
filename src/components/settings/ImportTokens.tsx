import { useCallback, useEffect, useState } from 'react'
import { Button, Confirm, EmptyState, List, ListItem, Notice, Section } from '../ui/kit'
import { SegmentedButton, TextField } from '../ui/m3'
import { useToast } from '../ui/Toast'
import {
  IMPORT_TOKEN_LIMIT, IMPORT_TOKEN_NAME_MAX, createImportToken, isTokenExpired, listImportTokens, revokeImportToken,
  type CreatedImportToken, type ImportToken,
} from '../../lib/importTokens'

type Expiry = '30' | '90' | '365' | 'none'

const EXPIRY_OPTIONS: { key: Expiry; label: string }[] = [
  { key: '30', label: '30日' },
  { key: '90', label: '90日' },
  { key: '365', label: '1年' },
  { key: 'none', label: '期限なし' },
]

const formatDate = (iso: string) =>
  new Date(iso).toLocaleDateString('ja-JP', { year: 'numeric', month: 'numeric', day: 'numeric' })

function describe(t: ImportToken): string {
  const parts = [`${t.token_prefix}…`, `${formatDate(t.created_at)} に作成`]
  parts.push(t.last_used_at ? `最後に使ったのは ${formatDate(t.last_used_at)}` : 'まだ使われていません')
  if (t.expires_at) parts.push(isTokenExpired(t) ? '期限切れ' : `${formatDate(t.expires_at)} まで有効`)
  return parts.join(' ・ ')
}

/**
 * 設定の取り込みタブ。外部の道具から課題を登録するための個人トークンを作る・取り消す。
 * トークンそのものは作った直後にだけ表示する（River にはハッシュしか残らない）
 */
export default function ImportTokens() {
  const { showToast } = useToast()
  const [tokens, setTokens] = useState<ImportToken[] | null>(null)
  const [loadError, setLoadError] = useState<string | null>(null)
  const [name, setName] = useState('')
  const [expiry, setExpiry] = useState<Expiry>('365')
  const [creating, setCreating] = useState(false)
  const [createError, setCreateError] = useState<string | null>(null)
  const [created, setCreated] = useState<CreatedImportToken | null>(null)
  const [revokeTarget, setRevokeTarget] = useState<string | null>(null)
  const [revoking, setRevoking] = useState(false)

  const load = useCallback(async () => {
    try {
      setTokens(await listImportTokens())
      setLoadError(null)
    } catch (e) {
      setLoadError((e as Error).message)
    }
  }, [])

  useEffect(() => { void load() }, [load])

  const active = (tokens ?? []).filter(t => !t.revoked_at)
  const usable = active.filter(t => !isTokenExpired(t))
  const trimmed = name.trim()
  const atLimit = usable.length >= IMPORT_TOKEN_LIMIT

  const create = async () => {
    if (!trimmed || atLimit) return
    setCreating(true)
    setCreateError(null)
    try {
      const t = await createImportToken(trimmed, expiry === 'none' ? null : Number(expiry))
      setCreated(t)
      setName('')
      await load()
    } catch (e) {
      setCreateError((e as Error).message)
    } finally {
      setCreating(false)
    }
  }

  const copy = async (token: string) => {
    try {
      await navigator.clipboard.writeText(token)
      showToast('トークンをコピーしました', 'success')
    } catch {
      showToast('コピーできませんでした。欄を選んで手でコピーしてください', 'error')
    }
  }

  const revoke = async (id: string) => {
    setRevoking(true)
    try {
      await revokeImportToken(id)
      if (created?.id === id) setCreated(null)
      showToast('トークンを取り消しました', 'success')
      setRevokeTarget(null)
      await load()
    } catch (e) {
      showToast((e as Error).message, 'error')
    } finally {
      setRevoking(false)
    }
  }

  return <>
    <Section
      title="取り込み用のトークン"
      description="大学のポータルなどから課題を自動で登録する道具に渡す鍵です。トークンを渡した道具は、あなたが参加している講義に課題を追加・更新し、あなたの状態を提出済みにできます。課題の削除や講義の設定の変更はできません"
    >
      {created && (
        <Notice tone="warning">
          <div style={{ display: 'flex', flexDirection: 'column', gap: 'var(--space-2)' }}>
            <span>{created.name} のトークンです。この画面を離れると二度と表示できないので、今コピーして道具に設定してください</span>
            <div style={{ display: 'flex', gap: 'var(--space-2)', alignItems: 'center' }}>
              <input
                readOnly
                value={created.token}
                aria-label="作ったトークン"
                onFocus={e => e.currentTarget.select()}
                style={{
                  flex: 1, minWidth: 0, padding: 'var(--space-2) var(--space-3)', borderRadius: 'var(--shape-xs)',
                  border: '1px solid var(--border-strong)', background: 'var(--surface)', color: 'var(--text-primary)',
                  fontFamily: 'ui-monospace, monospace', fontSize: 13,
                }}
              />
              <Button variant="primary" size="sm" onClick={() => void copy(created.token)}>コピー</Button>
            </div>
            <div>
              <Button variant="ghost" size="sm" onClick={() => setCreated(null)}>コピーしたので隠す</Button>
            </div>
          </div>
        </Notice>
      )}

      <TextField
        label="名前"
        value={name}
        onChange={e => setName(e.target.value)}
        maxLength={IMPORT_TOKEN_NAME_MAX}
        placeholder="例: KITナビの取り込み"
        supportingText="どの道具に渡したかがわかる名前にしておくと、あとで取り消すときに迷いません"
      />
      <SegmentedButton
        label="有効期限"
        block
        value={expiry}
        onChange={setExpiry}
        options={EXPIRY_OPTIONS}
      />
      {atLimit && <Notice tone="info">有効なトークンは {IMPORT_TOKEN_LIMIT} 個までです。使っていないものを取り消すと新しく作れます</Notice>}
      {createError && <Notice tone="danger">{createError}</Notice>}
      <div style={{ display: 'flex', justifyContent: 'flex-end' }}>
        <Button variant="primary" loading={creating} disabled={!trimmed || atLimit} onClick={() => void create()}>トークンを作る</Button>
      </div>
    </Section>

    <Section title="作ったトークン" count={tokens ? active.length : undefined}>
      {loadError && <Notice tone="danger">{loadError}</Notice>}
      {tokens && active.length === 0 && (
        <EmptyState compact title="トークンはまだありません" description="作ったトークンはここに並び、いつでも取り消せます" />
      )}
      {active.length > 0 && (
        <List>
          {active.map(t => (
            <div key={t.id} style={{ display: 'flex', flexDirection: 'column', gap: 'var(--space-2)' }}>
              <ListItem
                title={t.name}
                subtitle={describe(t)}
                trailing={
                  <Button variant="danger" size="sm" onClick={() => setRevokeTarget(t.id)} disabled={revokeTarget === t.id}>
                    取り消す
                  </Button>
                }
              />
              {revokeTarget === t.id && (
                <Confirm
                  message={`${t.name} を取り消しますか？`}
                  detail="このトークンを使っている道具は、すぐに課題を登録できなくなります。元に戻せません"
                  confirmLabel="取り消す"
                  busy={revoking}
                  onConfirm={() => void revoke(t.id)}
                  onCancel={() => setRevokeTarget(null)}
                />
              )}
            </div>
          ))}
        </List>
      )}
    </Section>
  </>
}
