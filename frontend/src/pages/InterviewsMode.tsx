import { useState } from 'react'
import ModeLayout from '../components/ModeLayout'
import UploadDropzone from '../components/UploadDropzone'
import PromptField from '../components/PromptField'
import AgeCategorySelector from '../components/AgeCategorySelector'
import GenerateButton from '../components/GenerateButton'
import JobProgress from '../components/JobProgress'
import UploadProgressBar from '../components/UploadProgressBar'
import { submitGenerateWithProgress, pollJob, type JobStatus } from '../api/client'

export default function InterviewsMode() {
  const [files, setFiles] = useState<File[]>([])
  const [prompt, setPrompt] = useState('')
  const [age, setAge] = useState('all_ages')
  const [aspect, setAspect] = useState<'9:16' | '1:1'>('9:16')
  const [burnCaptions, setBurnCaptions] = useState(true)
  const [job, setJob] = useState<JobStatus | null>(null)
  const [submitting, setSubmitting] = useState(false)
  const [uploadPercent, setUploadPercent] = useState<number | null>(null)

  const handleGenerate = async () => {
    if (files.length === 0) return
    setSubmitting(true)
    setJob(null)
    setUploadPercent(0)
    try {
      const form = new FormData()
      files.forEach((f) => form.append('files', f))
      form.append('prompt', prompt)
      form.append('age_category', age)
      form.append('aspect', aspect)
      form.append('burn_captions', String(burnCaptions))
      const { job_id } = await submitGenerateWithProgress('/api/interviews/generate', form, setUploadPercent)
      setUploadPercent(null)
      pollJob(job_id, setJob)
    } catch (e) {
      setUploadPercent(null)
      setJob({
        id: '',
        mode: 'interviews',
        status: 'error',
        progress: '',
        error: e instanceof Error ? e.message : 'Upload failed',
        meta: {},
        download_url: null,
      })
    } finally {
      setSubmitting(false)
    }
  }

  const isProcessing = job?.status === 'queued' || job?.status === 'processing'

  return (
    <ModeLayout
      title="Interviews"
      description="Upload raw interview footage and get back a short, engaging clip with the best moments, dead air trimmed, and captions."
    >
      <UploadDropzone
        label="Interview footage"
        hint="Upload one or more clips — they'll be combined before editing"
        accept="video/*"
        multiple
        files={files}
        onFilesChange={setFiles}
      />

      <PromptField value={prompt} onChange={setPrompt} />

      <AgeCategorySelector value={age} onChange={setAge} />

      <div>
        <label className="text-sm font-medium text-neutral-200">Output aspect ratio</label>
        <div className="mt-2 flex gap-2">
          {(['9:16', '1:1'] as const).map((a) => (
            <button
              key={a}
              type="button"
              onClick={() => setAspect(a)}
              className={`rounded-lg border px-4 py-1.5 text-sm ${
                aspect === a ? 'border-violet-500 bg-violet-600 text-white' : 'border-neutral-700 bg-neutral-900 text-neutral-300'
              }`}
            >
              {a === '9:16' ? 'Vertical (9:16)' : 'Square (1:1)'}
            </button>
          ))}
        </div>
      </div>

      <label className="flex items-center gap-2 text-sm text-neutral-300">
        <input type="checkbox" checked={burnCaptions} onChange={(e) => setBurnCaptions(e.target.checked)} className="h-4 w-4 accent-violet-600" />
        Burn in captions
      </label>

      <GenerateButton onClick={handleGenerate} disabled={files.length === 0} loading={submitting || isProcessing} />

      {uploadPercent !== null && <UploadProgressBar percent={uploadPercent} />}
      <JobProgress job={job} />
    </ModeLayout>
  )
}
