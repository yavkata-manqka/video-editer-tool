import { useState } from 'react'
import ModeLayout from '../components/ModeLayout'
import UploadDropzone from '../components/UploadDropzone'
import PromptField from '../components/PromptField'
import AgeCategorySelector from '../components/AgeCategorySelector'
import GenerateButton from '../components/GenerateButton'
import JobProgress from '../components/JobProgress'
import UploadProgressBar from '../components/UploadProgressBar'
import { submitGenerateWithProgress, pollJob, type JobStatus } from '../api/client'

export default function ProfessionalMode() {
  const [files, setFiles] = useState<File[]>([])
  const [musicFiles, setMusicFiles] = useState<File[]>([])
  const [prompt, setPrompt] = useState('')
  const [age, setAge] = useState('all_ages')
  const [burnCaptions, setBurnCaptions] = useState(false)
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
      if (musicFiles[0]) form.append('music', musicFiles[0])
      form.append('prompt', prompt)
      form.append('age_category', age)
      form.append('burn_captions', String(burnCaptions))
      const { job_id } = await submitGenerateWithProgress('/api/professional/generate', form, setUploadPercent)
      setUploadPercent(null)
      pollJob(job_id, setJob)
    } catch (e) {
      setUploadPercent(null)
      setJob({
        id: '',
        mode: 'professional',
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
      title="Professional Videos"
      description="Upload raw footage (one or more clips) and get back a polished, cinematic-feeling edit with smooth transitions, color grading, and music."
    >
      <UploadDropzone label="Raw footage" hint="Upload one or more clips — they'll be sequenced in the order you add them" accept="video/*" multiple files={files} onFilesChange={setFiles} />

      <UploadDropzone label="Background music (optional)" hint="Leave empty to use a bundled royalty-free track" accept="audio/*" files={musicFiles} onFilesChange={setMusicFiles} />

      <PromptField value={prompt} onChange={setPrompt} />

      <AgeCategorySelector value={age} onChange={setAge} />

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
