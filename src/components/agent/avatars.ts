// Avatar registry for the specialized accountant agent.
//
// Clean line illustrations that match the editorial monochrome brand. 8
// hand-picked faces, distinct without being overwhelming. The user picks one
// during Phase B review; the choice is persisted as agent_profiles.avatar_id.
//
// The SVGs are self-hosted under public/agent-avatars, so no page view sends
// the user's IP, user-agent or referer to a third party, and a self-hosted or
// firewalled install shows the faces too. The artwork is public domain
// (CC0 1.0), so it carries no attribution.

export interface AvatarOption {
  id: string
  label: string
  url: string
}

// Labels are just for the picker tooltip; the user names the agent themselves
// in the adjacent text field.
export const AVATAR_OPTIONS: readonly AvatarOption[] = [
  { id: 'face-1', label: 'Linn', url: '/agent-avatars/face-1.svg' },
  { id: 'face-2', label: 'Erik', url: '/agent-avatars/face-2.svg' },
  { id: 'face-3', label: 'Maja', url: '/agent-avatars/face-3.svg' },
  { id: 'face-4', label: 'Anders', url: '/agent-avatars/face-4.svg' },
  { id: 'face-5', label: 'Karin', url: '/agent-avatars/face-5.svg' },
  { id: 'face-6', label: 'Johan', url: '/agent-avatars/face-6.svg' },
  { id: 'face-7', label: 'Eva', url: '/agent-avatars/face-7.svg' },
  { id: 'face-8', label: 'Per', url: '/agent-avatars/face-8.svg' },
]

export function getAvatarUrl(avatarId: string | null | undefined): string | null {
  if (!avatarId) return null
  return AVATAR_OPTIONS.find((a) => a.id === avatarId)?.url ?? null
}
