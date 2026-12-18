import { useEffect, useState } from 'react'
import { TriangleAlert } from 'lucide-react'
import { compatibilityWarning, loadDeviceCapabilities } from '../lib/capabilities'

export default function CompatibilityBanner() {
  const [warning, setWarning] = useState('')

  useEffect(() => {
    let active = true
    loadDeviceCapabilities().then((capabilities) => {
      if (active && capabilities) setWarning(compatibilityWarning(capabilities))
    })
    return () => {
      active = false
    }
  }, [])

  if (!warning) return null
  return (
    // On the video: stage material in every theme, with the warning hue as
    // the only color.
    <div role="status" className="stage-pin fixed inset-x-3 top-[calc(max(0.5rem,env(safe-area-inset-top))+2rem)] z-50 mx-auto flex max-w-xl items-center gap-2.5 rounded-2xl px-3.5 py-2.5 text-[12.5px] font-medium">
      <TriangleAlert className="size-4 shrink-0 text-[#f2c55c]" />
      <span>{warning}</span>
    </div>
  )
}
