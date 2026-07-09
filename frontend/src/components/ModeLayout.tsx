import { Link } from 'react-router-dom'
import type { ReactNode } from 'react'

type Props = {
  title: string
  description: string
  experimental?: boolean
  children: ReactNode
}

export default function ModeLayout({ title, description, experimental, children }: Props) {
  return (
    <div className="mx-auto min-h-screen max-w-2xl px-6 py-12">
      <Link to="/" className="text-sm text-neutral-500 hover:text-neutral-300">
        ← Back to modes
      </Link>
      <div className="mt-4 flex items-center gap-3">
        <h1 className="text-2xl font-semibold text-white">{title}</h1>
        {experimental && (
          <span className="rounded-full bg-amber-500/15 px-2 py-0.5 text-[10px] font-semibold uppercase tracking-wide text-amber-400">
            Experimental
          </span>
        )}
      </div>
      <p className="mt-2 text-sm text-neutral-400">{description}</p>
      <div className="mt-8 space-y-6">{children}</div>
    </div>
  )
}
