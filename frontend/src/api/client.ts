export type AgeCategory = { key: string; label: string }

export type JobStatus = {
  id: string
  mode: string
  status: 'queued' | 'processing' | 'done' | 'error'
  progress: string
  error: string | null
  meta: Record<string, unknown>
  download_url: string | null
}

export async function fetchAgeCategories(): Promise<AgeCategory[]> {
  const res = await fetch('/api/age-categories')
  if (!res.ok) throw new Error('Failed to load age categories')
  return res.json()
}

export async function submitGenerate(endpoint: string, formData: FormData): Promise<{ job_id: string }> {
  const res = await fetch(endpoint, { method: 'POST', body: formData })
  if (!res.ok) {
    const text = await res.text().catch(() => '')
    throw new Error(`Request failed (${res.status}): ${text || res.statusText}`)
  }
  return res.json()
}

export async function getJobStatus(jobId: string): Promise<JobStatus> {
  const res = await fetch(`/api/jobs/${jobId}`)
  if (!res.ok) throw new Error('Failed to fetch job status')
  return res.json()
}

export function pollJob(
  jobId: string,
  onUpdate: (status: JobStatus) => void,
  intervalMs = 1500,
): () => void {
  let stopped = false
  const tick = async () => {
    if (stopped) return
    try {
      const status = await getJobStatus(jobId)
      onUpdate(status)
      if (status.status === 'done' || status.status === 'error') return
    } catch {
      // transient network hiccup; keep polling
    }
    if (!stopped) setTimeout(tick, intervalMs)
  }
  tick()
  return () => {
    stopped = true
  }
}
