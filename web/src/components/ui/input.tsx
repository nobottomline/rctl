import * as React from "react"
import { cn } from "../../lib/cn"

// Text fields: native inputs (Base UI's Input adds only form-field context
// this client does not use). 16px text on touch screens so iOS never zooms the page in on
// focus (the stage would be left scaled); 13px from the desktop layout up.
const field =
  "w-full min-w-0 rounded-lg border border-foreground/12 bg-card px-2.5 text-base text-foreground transition-[color,background-color,border-color,box-shadow] outline-none placeholder:text-muted-foreground focus-visible:border-ring focus-visible:ring-1 focus-visible:ring-ring disabled:pointer-events-none disabled:cursor-not-allowed disabled:bg-wash disabled:opacity-50 aria-invalid:border-destructive sm:text-[13px] dark:border-foreground/10 dark:bg-wash"

function Input({ className, type, ...props }: React.ComponentProps<"input">) {
  return (
    <input
      type={type}
      data-slot="input"
      className={cn(field, "h-9", className)}
      {...props}
    />
  )
}

function Textarea({ className, ...props }: React.ComponentProps<"textarea">) {
  return (
    <textarea
      data-slot="textarea"
      className={cn(field, "min-h-16 resize-none py-2", className)}
      {...props}
    />
  )
}

export { Input, Textarea }
