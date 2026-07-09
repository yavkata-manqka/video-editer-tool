import { useEffect, useState } from 'react'
import { fetchAgeCategories, type AgeCategory } from '../api/client'

const FALLBACK: AgeCategory[] = [
  { key: 'kids', label: 'Kids' },
  { key: 'teens', label: 'Teens' },
  { key: 'young_adult', label: 'Young Adult' },
  { key: 'adult', label: 'Adult' },
  { key: 'all_ages', label: 'All Ages' },
]

type Props = {
  value: string
  onChange: (value: string) => void
}

export default function AgeCategorySelector({ value, onChange }: Props) {
  const [categories, setCategories] = useState<AgeCategory[]>(FALLBACK)

  useEffect(() => {
    fetchAgeCategories()
      .then(setCategories)
      .catch(() => setCategories(FALLBACK))
  }, [])

  return (
    <div>
      <label className="text-sm font-medium text-neutral-200">Age category</label>
      <p className="mt-1 text-xs text-neutral-500">Influences pacing, music choice, language filtering, and tone</p>
      <div className="mt-2 flex flex-wrap gap-2">
        {categories.map((c) => (
          <button
            key={c.key}
            type="button"
            onClick={() => onChange(c.key)}
            className={`rounded-full border px-4 py-1.5 text-sm transition-colors ${
              value === c.key
                ? 'border-violet-500 bg-violet-600 text-white'
                : 'border-neutral-700 bg-neutral-900 text-neutral-300 hover:border-neutral-500'
            }`}
          >
            {c.label}
          </button>
        ))}
      </div>
    </div>
  )
}
