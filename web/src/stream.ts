import type { State } from './api'

export type Connection = 'connecting' | 'live' | 'lost' | 'signed-out'

type Options = {
  onState: (state: State) => void
  onConnection: (connection: Connection) => void
  source?: (url: string) => EventSource
  fetch?: (url: string) => Promise<{ status: number }>
}

const retryDelay = 3000

/** Follows /api/v2/events until stopped. Each event replaces the whole state. */
export function followState({ onState, onConnection, source = url => new EventSource(url), fetch = url => globalThis.fetch(url) }: Options) {
  let events: EventSource | undefined
  let timer: ReturnType<typeof setTimeout> | undefined
  let stopped = false

  const open = () => {
    clearTimeout(timer)
    events?.close()
    const current = source('/api/v2/events')
    events = current
    current.addEventListener('state', event => {
      onState(JSON.parse(event.data))
      onConnection('live')
    })
    current.onerror = async () => {
      onConnection('lost')
      // The browser retries a dropped stream itself. It gives up after an HTTP
      // error and does not say which, so a plain request finds out.
      if (current.readyState !== EventSource.CLOSED) return
      const status = await fetch('/api/v2/state').then(response => response.status, () => 0)
      if (stopped || events !== current) return
      if (status === 401) onConnection('signed-out')
      else timer = setTimeout(open, retryDelay)
    }
  }

  open()
  return {
    reopen: open,
    stop() {
      stopped = true
      clearTimeout(timer)
      events?.close()
    },
  }
}
