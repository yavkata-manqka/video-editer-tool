import { Routes, Route } from 'react-router-dom'
import Home from './pages/Home'
import InterviewsMode from './pages/InterviewsMode'
import ProfessionalMode from './pages/ProfessionalMode'
import SameVideoMode from './pages/SameVideoMode'

function App() {
  return (
    <Routes>
      <Route path="/" element={<Home />} />
      <Route path="/interviews" element={<InterviewsMode />} />
      <Route path="/professional" element={<ProfessionalMode />} />
      <Route path="/same-video" element={<SameVideoMode />} />
    </Routes>
  )
}

export default App
