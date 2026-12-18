import * as React from "react"
import { Slot } from "@radix-ui/react-slot"
import { cva, type VariantProps } from "class-variance-authority"
import { SpinnerIcon } from '@/components/icons'
import { cn } from "@/lib/utils"

// Buttons (levelpartner.ai app look, 2026-12-15): 8px rectangles, never
// pills, 14px/600. A quiet button is white with a 1px #EAECF0 border and
// #475467 text; the primary is solid blue, one per screen. No press motion
// and no lift. Change the look here, never per call site.
const buttonVariants = cva(
  "inline-flex items-center justify-center gap-1.5 whitespace-nowrap rounded-lg font-semibold transition-[background-color,box-shadow,color] duration-150 pointer-coarse:min-h-10 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring/70 focus-visible:ring-offset-1 focus-visible:ring-offset-background disabled:pointer-events-none disabled:bg-head disabled:text-faint disabled:shadow-raised aria-disabled:pointer-events-none aria-disabled:bg-head aria-disabled:text-faint",
  {
    variants: {
      variant: {
        // active: mirrors hover: on every variant. Tailwind 4 gates hover:
        // behind (hover: hover), so on touch devices these are the only
        // pointer-down feedback a button gives besides the press scale.
        default:
          "bg-primary text-primary-foreground hover:bg-primary/90 active:bg-primary/90",
        outline:
          "bg-control text-label shadow-raised hover:bg-head hover:text-strong active:bg-head",
        ghost:
          "text-label hover:bg-secondary/60 hover:text-strong active:bg-secondary/60 active:text-strong",
        destructive:
          "bg-control text-destructive shadow-raised hover:bg-destructive/6 active:bg-destructive/6",
        link:
          "h-auto px-0 text-strong underline decoration-foreground/25 underline-offset-[3px] hover:decoration-foreground/60 active:scale-100",
        // Quiet row actions (Stil v3 polish P1): plain text at rest, the
        // raised surface (row) or the primary fill (row-primary) while the
        // row (a `group`) is hovered or the button has keyboard focus. A row
        // action that needs attention (Matcha Faktura 1043, Välj kategori)
        // stays outline so it stands out; touch shows the surface always.
        row:
          "text-label group-hover:bg-control group-hover:text-strong group-hover:shadow-raised focus-visible:bg-control focus-visible:shadow-raised pointer-coarse:bg-control pointer-coarse:shadow-raised aria-expanded:bg-control aria-expanded:shadow-raised",
        "row-primary":
          "text-label group-hover:bg-primary group-hover:text-primary-foreground focus-visible:bg-primary focus-visible:text-primary-foreground pointer-coarse:bg-primary pointer-coarse:text-primary-foreground",
        // The confirmation chip (DoneChip) as a button: green only while it
        // confirms, before the row folds away.
        success:
          "bg-success/9 text-success hover:bg-success/12 active:bg-success/12",
      },
      // One height per job, one text size for all: default 32px in rows,
      // lists and dialogs; toolbar 36px beside the toolbar controls and in
      // the top bar (check:guards toolbar-button-size); lg 44px for auth and
      // touch-critical actions.
      // Never override the height per call site. Touch screens get a 40px
      // minimum from pointer-coarse:min-h-10 above.
      size: {
        default: "h-8 px-3 text-[14px]",
        toolbar: "h-9 px-3.5 text-[14px]",
        lg: "h-11 px-5 text-[14px]",
        icon: "h-8 w-8 pointer-coarse:min-w-10",
        "icon-toolbar": "h-9 w-9 pointer-coarse:min-w-10",
      },
    },
    // A link is text in the line: the size's height and padding never apply
    // (compound classes land after the size's, so they win the merge).
    compoundVariants: [{ variant: "link", className: "h-auto px-0" }],
    defaultVariants: {
      variant: "default",
      size: "default",
    },
  }
)

export interface ButtonProps
  extends React.ButtonHTMLAttributes<HTMLButtonElement>,
    VariantProps<typeof buttonVariants> {
  asChild?: boolean
  /** Shows the spinner and disables the button while an action runs. The
   *  button owns the spinner's size and spacing; call sites never render
   *  their own SpinnerIcon inside a Button. */
  loading?: boolean
}

const Button = React.forwardRef<HTMLButtonElement, ButtonProps>(
  ({ className, variant, size, asChild = false, loading = false, disabled, children, ...props }, ref) => {
    const Comp = asChild ? Slot : "button"
    // data-ph-unmask: button labels are static i18n chrome in session
    // replays. Combobox-style triggers render a selected VALUE (user data),
    // so they stay masked; a call site whose label carries user data adds
    // data-ph-mask, which wins over unmask on the same element.
    const phUnmask = props.role === "combobox" ? {} : { "data-ph-unmask": "" }
    // A primary action is one of the clicks analytics records (client.ts
    // ANALYTICS_CLICK_SCOPE): the menu, the top bar and these.
    const phCapture = (variant ?? "default") === "default" ? { "data-ph-capture": "" } : {}
    return (
      <Comp
        {...phUnmask}
        {...phCapture}
        className={cn(buttonVariants({ variant, size, className }))}
        ref={ref}
        disabled={disabled || loading}
        aria-busy={loading || undefined}
        {...props}
      >
        {/* Slot needs exactly one child, so asChild buttons skip the spinner.
            The spinner is always mounted and only hidden, so toggling
            `loading` never adds or removes a DOM node next to the label.
            Browser page translation (Chrome's Google Translate) replaces
            the label's text node with its own; when the toggle re-parented
            the label, React removed a text node that was no longer there
            and the page fell into the error boundary the moment a booking
            was refused and the row's Bokför button stopped loading
            (NotFoundError on removeChild, crm#1046). The button's gap
            spaces it from the label; a hidden spinner takes no gap. */}
        {asChild ? (
          children
        ) : (
          <>
            <SpinnerIcon
              className={cn("h-3.5 w-3.5 shrink-0 animate-spin", !loading && "hidden")}
              aria-hidden="true"
            />
            {children}
          </>
        )}
      </Comp>
    )
  }
)
Button.displayName = "Button"

export { Button, buttonVariants }
