import { Tabs as TabsPrimitive } from "@base-ui/react/tabs"
import { cn } from "../../lib/cn"

/* Tabs: one surface glides to the active tab (no per-tab background swap). */
function Tabs({ className, ...props }: TabsPrimitive.Root.Props) {
  return <TabsPrimitive.Root data-slot="tabs" className={cn("flex flex-col gap-2", className)} {...props} />
}

function TabsList({ className, children, ...props }: TabsPrimitive.List.Props) {
  return (
    <TabsPrimitive.List
      data-slot="tabs-list"
      className={cn("relative flex h-9 items-center rounded-full bg-wash p-0.5 text-muted-foreground", className)}
      {...props}
    >
      {children}
      <TabsPrimitive.Indicator className="absolute top-(--active-tab-top) left-(--active-tab-left) z-0 h-(--active-tab-height) w-(--active-tab-width) rounded-full bg-card shadow-lift transition-[left,width] duration-300 ease-(--ease-glide) motion-reduce:transition-none dark:bg-wash-strong dark:shadow-none" />
    </TabsPrimitive.List>
  )
}

function TabsTrigger({ className, ...props }: TabsPrimitive.Tab.Props) {
  return (
    <TabsPrimitive.Tab
      data-slot="tabs-trigger"
      className={cn(
        "relative z-10 inline-flex h-full flex-1 items-center justify-center gap-1.5 rounded-full px-2.5 text-[13px] font-medium whitespace-nowrap transition-colors outline-none hover:text-foreground focus-visible:ring-3 focus-visible:ring-ring/40 data-active:text-foreground [&_svg]:size-3.5 [&_svg]:shrink-0",
        className
      )}
      {...props}
    />
  )
}

export { Tabs, TabsList, TabsTrigger }
