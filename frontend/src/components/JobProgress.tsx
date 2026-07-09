import type { JobStatus } from '../api/client'

type Props = {
  job: JobStatus | null
}

export default function JobProgress({ job }: Props) {
  if (!job) return null

  if (job.status === 'error') {
    return (
      <div className="mt-6 rounded-lg border border-red-900 bg-red-950/40 p-4 text-sm text-red-300">
        <p className="font-medium">Something went wrong</p>
        <p className="mt-1 text-red-400">{job.error}</p>
      </div>
    )
  }

  if (job.status === 'done') {
    return (
      <div className="mt-6 rounded-lg border border-emerald-900 bg-emerald-950/40 p-4">
        <p className="text-sm font-medium text-emerald-300">Your edit is ready</p>
        <a
          href={job.download_url ?? '#'}
          download
          className="mt-3 inline-block rounded-lg bg-emerald-600 px-4 py-2 text-sm font-semibold text-white hover:bg-emerald-500"
        >
          Download video
        </a>
        {Object.keys(job.meta).length > 0 && (
          <dl className="mt-4 grid grid-cols-2 gap-x-4 gap-y-1 text-xs text-neutral-400">
            {Object.entries(job.meta).map(([k, v]) => (
              <div key={k} className="contents">
                <dt className="text-neutral-500">{k.replace(/_/g, ' ')}</dt>
                <dd className="text-neutral-300">{String(v)}</dd>
              </div>
            ))}
          </dl>
        )}
      </div>
    )
  }

  return (
    <div className="mt-6 rounded-lg border border-neutral-800 bg-neutral-900/60 p-4">
      <div className="flex items-center gap-3">
        <span className="h-2.5 w-2.5 animate-pulse rounded-full bg-violet-500" />
        <p className="text-sm text-neutral-300">{job.progress}</p>
      </div>
    </div>
  )
}
