import { Link } from 'react-router-dom'

const MODES = [
  {
    to: '/interviews',
    title: 'Interviews',
    description: 'Turn raw interview footage into short, engaging clips for social media — auto-cut highlights, captions, dead-air removal.',
    icon: '🎙️',
  },
  {
    to: '/professional',
    title: 'Professional Videos',
    description: 'High-quality, cinematic-feeling edits from raw footage — smooth transitions, color grading, background music.',
    icon: '🎬',
  },
  {
    to: '/same-video',
    title: 'Same Videos',
    description: 'Match the cut pacing and transition style of a reference video and apply it to your own raw footage.',
    icon: '🧬',
    experimental: true,
  },
]

export default function Home() {
  return (
    <div className="mx-auto flex min-h-screen max-w-4xl flex-col items-center justify-center px-6 py-16">
      <h1 className="text-3xl font-semibold text-white sm:text-4xl">AI Video Editor</h1>
      <p className="mt-3 max-w-xl text-center text-neutral-400">
        Choose an editing mode to get started. Each mode takes your footage, a short prompt, and an age category — then
        hands you back a ready-to-share edit.
      </p>

      <div className="mt-12 grid w-full grid-cols-1 gap-5 sm:grid-cols-3">
        {MODES.map((mode) => (
          <Link
            key={mode.to}
            to={mode.to}
            className="group relative flex flex-col rounded-2xl border border-neutral-800 bg-neutral-900/60 p-6 text-left transition-colors hover:border-violet-500 hover:bg-neutral-900"
          >
            {mode.experimental && (
              <span className="absolute right-4 top-4 rounded-full bg-amber-500/15 px-2 py-0.5 text-[10px] font-semibold uppercase tracking-wide text-amber-400">
                Experimental
              </span>
            )}
            <span className="text-3xl">{mode.icon}</span>
            <h2 className="mt-4 text-lg font-semibold text-white">{mode.title}</h2>
            <p className="mt-2 text-sm text-neutral-400">{mode.description}</p>
            <span className="mt-4 text-sm font-medium text-violet-400 group-hover:text-violet-300">Get started →</span>
          </Link>
        ))}
      </div>
    </div>
  )
}
