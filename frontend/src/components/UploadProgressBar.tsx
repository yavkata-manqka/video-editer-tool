type Props = {
  percent: number
}

export default function UploadProgressBar({ percent }: Props) {
  return (
    <div className="mt-6 rounded-lg border border-neutral-800 bg-neutral-900/60 p-4">
      <div className="flex items-center justify-between text-sm text-neutral-300">
        <span>Uploading…</span>
        <span>{percent}%</span>
      </div>
      <div className="mt-2 h-2 w-full overflow-hidden rounded-full bg-neutral-800">
        <div
          className="h-full rounded-full bg-violet-600 transition-all duration-150"
          style={{ width: `${percent}%` }}
        />
      </div>
    </div>
  )
}
