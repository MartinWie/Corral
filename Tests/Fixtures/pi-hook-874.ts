// Corral status reporter for PI. Installed by Corral; no-op outside Corral terminals.
import net from "node:net"

export default function (pi: any) {
  const surface = process.env.CORRAL_SURFACE_ID
  const socketPath = process.env.CORRAL_SOCKET
  if (!surface || !socketPath) return

  const send = (event: string, ctx?: any, extra: Record<string, unknown> = {}) => {
    try {
      const sessionFile = ctx?.sessionManager?.getSessionFile?.()
      const s = net.createConnection(socketPath)
      s.on("error", () => {})
      s.end(JSON.stringify({
        surface, agent: "pi", event,
        payload: { session_id: sessionFile, cwd: ctx?.cwd ?? process.cwd(), ...extra },
      }) + "\n")
    } catch {}
  }

  for (const ev of ["session_start", "agent_start", "agent_end", "session_shutdown"]) {
    pi.on(ev, async (_event: any, ctx: any) => { send(ev, ctx) })
  }
}