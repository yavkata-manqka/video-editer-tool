type Props = {
  onClick: () => void
  disabled?: boolean
  loading?: boolean
  label?: string
}

export default function GenerateButton({ onClick, disabled, loading, label = 'Generate Edit' }: Props) {
  return (
    <button
      type="button"
      onClick={onClick}
      disabled={disabled || loading}
      className="w-full rounded-lg bg-violet-600 px-6 py-3 text-sm font-semibold text-white transition-colors hover:bg-violet-500 disabled:cursor-not-allowed disabled:bg-neutral-800 disabled:text-neutral-500"
    >
      {loading ? 'Processing…' : label}
    </button>
  )
}
