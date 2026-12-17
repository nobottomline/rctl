import { useId, type ComponentType, type InputHTMLAttributes, type Ref } from 'react'
import type { LucideProps } from 'lucide-react'
import { Input } from '@/components/ui/input'
import { InputGroup, InputGroupAddon, InputGroupInput } from '@/components/ui/input-group'
import { cn } from '@/lib/utils'

// The older panels' labelled input, drawn with the new input. Use
// components/ui/field + input in new code.

export type FieldProps = InputHTMLAttributes<HTMLInputElement> & {
  label?: string
  hint?: string
  icon?: ComponentType<LucideProps>
  ref?: Ref<HTMLInputElement>
}

export function Field({ label, hint, className, icon: Icon, id, ...props }: FieldProps) {
  const fallback = useId()
  const inputId = id ?? fallback
  return (
    <div className="flex flex-col gap-2">
      {label && (
        <label htmlFor={inputId} className="text-sm font-medium">
          {label}
        </label>
      )}
      {Icon ? (
        <InputGroup className={cn('h-10', className)}>
          <InputGroupAddon>
            <Icon />
          </InputGroupAddon>
          <InputGroupInput id={inputId} {...props} />
        </InputGroup>
      ) : (
        <Input id={inputId} className={cn('h-10', className)} {...props} />
      )}
      {hint && <span className="text-xs text-muted-foreground">{hint}</span>}
    </div>
  )
}
