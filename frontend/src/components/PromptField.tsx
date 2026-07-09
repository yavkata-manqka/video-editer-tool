type Props = {
  value: string
  onChange: (value: string) => void
}

export default function PromptField({ value, onChange }: Props) {
  return (
    <div>
      <label className="text-sm font-medium text-neutral-200">Extra instructions (optional)</label>
      <textarea
        value={value}
        onChange={(e) => onChange(e.target.value)}
        placeholder='e.g. "make it upbeat", "focus on the funny moments", "keep it professional"'
        rows={2}
        className="mt-2 w-full resize-none rounded-lg border border-neutral-700 bg-neutral-900 px-3 py-2 text-sm text-neutral-100 placeholder-neutral-600 focus:border-violet-500 focus:outline-none"
      />
    </div>
  )
}
