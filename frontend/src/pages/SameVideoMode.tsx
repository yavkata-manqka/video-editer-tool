import { useState } from 'react'
import ModeLayout from '../components/ModeLayout'
import UploadDropzone from '../components/UploadDropzone'
import PromptField from '../components/PromptField'
import AgeCategorySelector from '../components/AgeCategorySelector'
import GenerateButton from '../components/GenerateButton'
import JobProgress from '../components/JobProgress'
import UploadProgressBar from '../components/UploadProgressBar'
import { submitGenerateWithProgress, pollJob, type JobStatus } from '../api/client'

export default function SameVideoMode() {
  const [reference, setReference] = useState<File[]>([])
  const [rawFiles, setRawFiles] = useState<File[]>([])
  const [prompt, setPrompt] = useState('')
  const [age, setAge] = useState('all_ages')
  const [burnCaptions, setBurnCaptions] = useState(false)
  const [job, setJob] = useState<JobStatus | null>(null)
  const [submitting, setSubmitting] = useState(false)
  const [uploadPercent, setUploadPercent] = useState<number | null>(null)

  const handleGenerate = async () => {
    if (reference.length === 0 || rawFiles.length === 0) return
    setSubmitting(true)
    setJob(null)
    setUploadPercent(0)
    try {
      const form = new FormData()
      form.append('reference', reference[0])
      rawFiles.forEach((f) => form.append('files', f))
      form.append('prompt', prompt)
      form.append('age_category', age)
      form.append('burn_captions', String(burnCaptions))
      const { job_id } = await submitGenerateWithProgress('/api/same-video/generate', form, setUploadPercent)
      setUploadPercent(null)
      pollJob(job_id, setJob)
    } catch (e) {
      setUploadPercent(null)
      setJob({
        id: '',
        mode: 'same-video',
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
      title="Same Videos"
      description="Upload a reference video that's already edited the way you like, plus your own raw footage. This mode is experimental — it currently matches cut length/pacing and transition style only (no color grade or music matching yet)."
      experimental
    >
      <UploadDropzone label="Reference video (already edited)" accept="video/*" files={reference} onFilesChange={setReference} />

      <UploadDropzone label="Your raw footage" hint="Upload one or more clips" accept="video/*" multiple files={rawFiles} onFilesChange={setRawFiles} />

      <PromptField value={prompt} onChange={setPrompt} />

      <AgeCategorySelector value={age} onChange={setAge} />

      <label className="flex items-center gap-2 text-sm text-neutral-300">
        <input type="checkbox" checked={burnCaptions} onChange={(e) => setBurnCaptions(e.target.checked)} className="h-4 w-4 accent-violet-600" />
        Burn in captions
      </label>

      <GenerateButton onClick={handleGenerate} disabled={reference.length === 0 || rawFiles.length === 0} loading={submitting || isProcessing} />

      {uploadPercent !== null && <UploadProgressBar percent={uploadPercent} />}
      <JobProgress job={job} />
    </ModeLayout>
  )
}
