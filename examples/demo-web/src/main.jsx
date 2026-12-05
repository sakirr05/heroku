import React from 'react'
import { createRoot } from 'react-dom/client'

function App() {
  return (
    <main style={{ fontFamily: 'system-ui, sans-serif', padding: '3rem', lineHeight: 1.6 }}>
      <h1>demo-web</h1>
      <p>
        Deployed by <code>git push lab1 main</code>. Vite built this, and nginx
        is serving the files straight off disk through the{' '}
        <code>current</code> symlink &mdash; there is no process to supervise.
      </p>
      <p>Built at {new Date().toISOString()} is baked into the bundle at build time.</p>
    </main>
  )
}

createRoot(document.getElementById('root')).render(<App />)
