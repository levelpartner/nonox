import * as React from "react"
import { cva, type VariantProps } from "class-variance-authority"
import { cn } from "@/lib/utils"

// Status pills: fully rounded, no border, 2px 8px, 12px/600, the status tint
// with the status text colour. Chips still mark exceptions only
// (convention 5): a normal state is muted text.
const badgeVariants = cva(
  "inline-flex h-5.5 items-center gap-1 whitespace-nowrap rounded-full px-2 text-[12px] font-semibold leading-4 transition-colors duration-150 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring/70 focus-visible:ring-offset-1",
  {
    variants: {
      variant: {
        // A neutral exception (Utkast, Krediterad).
        default: "bg-secondary text-label",
        secondary: "bg-secondary text-label",
        // Something not yet done (Ej skickad): a hairline, no fill.
        outline: "bg-control text-label shadow-[inset_0_0_0_1px_hsl(var(--border))]",
        // Needs attention (Förfallen, Delbetald): the amber tint, AA text.
        warning: "bg-attn-tint text-attn",
        // Wrong or reversed (Kredit, Avvisad).
        destructive: "bg-destructive-tint text-destructive",
        // Done or good (Betald, Godkänd).
        success: "bg-success-tint text-success",
      },
    },
    defaultVariants: {
      variant: "default",
    },
  }
)

export interface BadgeProps
  extends React.HTMLAttributes<HTMLDivElement>,
    VariantProps<typeof badgeVariants> {}

function Badge({ className, variant, ...props }: BadgeProps) {
  // data-ph-unmask: status chips are static i18n chrome in session replays;
  // a badge carrying user data adds data-ph-mask at the call site.
  return (
    <div data-ph-unmask="" className={cn(badgeVariants({ variant }), className)} {...props} />
  )
}

export { Badge, badgeVariants }
