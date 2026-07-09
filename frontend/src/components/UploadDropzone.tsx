import { useCallback, useRef, useState } from 'react'

type Props = {
  label: string
  hint?: string
  accept?: string
  multiple?: boolean
  files: File[]
  onFilesChange: (files: File[]) => void
}

export default function UploadDropzone({ label, hint, accept = 'video/*', multiple = false, files, onFilesChange }: Props) {
  const [dragOver, setDragOver] = useState(false)
  const inputRef = useRef<HTMLInputElement>(null)

  const handleFiles = useCallback(
    (list: FileList | null) => {
      if (!list || list.length === 0) return
      const incoming = Array.from(list)
      onFilesChange(multiple ? [...files, ...incoming] : [incoming[0]])
    },
    [files, multiple, onFilesChange],
  )

  const removeFile = (idx: number) => {
    onFilesChange(files.filter((_, i) => i !== idx))
  }

  return (
    <div>
      <div
        onDragOver={(e) => {
          e.preventDefault()
          setDragOver(true)
        }}
        onDragLeave={() => setDragOver(false)}
        onDrop={(e) => {
          e.preventDefault()
          setDragOver(false)
          handleFiles(e.dataTransfer.files)
        }}
        onClick={() => inputRef.current?.click()}
        className={`cursor-pointer rounded-xl border-2 border-dashed p-8 text-center transition-colors ${
          dragOver ? 'border-violet-400 bg-violet-950/30' : 'border-neutral-700 bg-neutral-900/40 hover:border-neutral-500'
        }`}
      >
        <p className="text-sm font-medium text-neutral-200">{label}</p>
        <p className="mt-1 text-xs text-neutral-500">Drag &amp; drop {multiple ? 'files' : 'a file'} here, or click to browse</p>
        {hint && <p className="mt-1 text-xs text-neutral-600">{hint}</p>}
        <input
          ref={inputRef}
          type="file"
          accept={accept}
          multiple={multiple}
          className="hidden"
          onChange={(e) => handleFiles(e.target.files)}
        />
      </div>
      {files.length > 0 && (
        <ul className="mt-3 space-y-1">
          {files.map((f, i) => (
            <li key={`${f.name}-${i}`} className="flex items-center justify-between rounded-lg bg-neutral-900 px-3 py-2 text-xs text-neutral-300">
              <span className="truncate">{f.name}</span>
              <button
                type="button"
                onClick={(e) => {
                  e.stopPropagation()
                  removeFile(i)
                }}
                className="ml-3 shrink-0 text-neutral-500 hover:text-red-400"
              >
                Remove
              </button>
            </li>
          ))}
        </ul>
      )}
    </div>
  )
}
