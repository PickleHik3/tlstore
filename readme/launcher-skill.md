# launcher-skill

Two skills that teach your coding agent the launcher it runs in.

## What your agent learns

- To run its work in a pane or window beside you, notify you and show you pictures.
- To answer your questions about the launcher from the user guide, which comes along.
- To read its answers aloud on the phone when you ask.

Say what you want: "How do I change the terminal font?", or "Read your answers aloud from now on."
Claude Code, Codex, OpenCode, pi and any other agent that reads skills finds them by itself.

## Good to know

- `claude-code` and `opencode` bring these skills with them. Install this item for any other agent.
- They go to `~/.agents/skills`, with links from `~/.claude/skills` and, once you have run Codex,
  `~/.codex/skills`.
- Start a new agent session after installing.
- Reading aloud needs the launcher's voice model: Settings → AI features → Local model → Get models →
  Read aloud.
