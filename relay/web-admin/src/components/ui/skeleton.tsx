import { cn } from "@/lib/utils"

function Skeleton({ className, ...props }: React.ComponentProps<"div">) {
  return (
    <div
      data-slot="skeleton"
      // The default corner has no specificity, so any rounded-* passed in
      // wins, semantic radii included (cn cannot merge those).
      className={cn("animate-pulse bg-wash [:where(&)]:rounded-lg", className)}
      {...props}
    />
  )
}

export { Skeleton }
