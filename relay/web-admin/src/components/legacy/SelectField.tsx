import { useId } from 'react'
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from '@/components/ui/select'

// The older panels' labelled select, drawn with the new select.

export function SelectField({ label, value, onValueChange, options, disabled, placeholder = 'Select…' }: {
  label: string
  value: string
  onValueChange: (value: string) => void
  options: { value: string; label: string }[]
  disabled?: boolean
  placeholder?: string
}) {
  const id = useId()
  return (
    <div className="flex flex-col gap-2">
      <label htmlFor={id} className="text-sm font-medium">{label}</label>
      <Select value={value || null} onValueChange={(v) => v !== null && onValueChange(String(v))} disabled={disabled}>
        <SelectTrigger id={id} className="h-10! w-full">
          <SelectValue placeholder={placeholder}>
            {(v: string | null) => options.find((o) => o.value === v)?.label ?? placeholder}
          </SelectValue>
        </SelectTrigger>
        <SelectContent>
          {options.map((option) => (
            <SelectItem key={option.value} value={option.value}>{option.label}</SelectItem>
          ))}
        </SelectContent>
      </Select>
    </div>
  )
}
