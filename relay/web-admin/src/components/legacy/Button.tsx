import type { ComponentProps, ReactNode } from 'react'
import { Button as BaseButton } from '@/components/ui/button'
import { Spinner } from '@/components/ui/spinner'
import { cn } from '@/lib/utils'

// The older panels' button, drawn with the new one. Use components/ui/button
// in new code.

type Variant = 'primary' | 'secondary' | 'ghost' | 'danger' | 'danger-solid'
type Size = 'sm' | 'md' | 'lg' | 'icon'

const VARIANT = {
  primary: 'default',
  secondary: 'outline',
  ghost: 'ghost',
  danger: 'destructive',
  'danger-solid': 'destructive',
} as const

const SIZE = { sm: 'sm', md: 'default', lg: 'lg', icon: 'icon' } as const

export type ButtonProps = Omit<ComponentProps<typeof BaseButton>, 'variant' | 'size' | 'children'> & {
  variant?: Variant
  size?: Size
  loading?: boolean
  children?: ReactNode
}

export function Button({ variant = 'secondary', size = 'md', loading = false, disabled, className, children, ...props }: ButtonProps) {
  return (
    <BaseButton
      variant={VARIANT[variant]}
      size={SIZE[size]}
      disabled={disabled || loading}
      className={cn(variant === 'danger-solid' && 'bg-destructive text-background hover:bg-destructive/90 dark:bg-destructive dark:hover:bg-destructive/90', className)}
      {...props}
    >
      {loading && <Spinner />}
      {children}
    </BaseButton>
  )
}
