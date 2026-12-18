import { useState, type FormEvent } from "react"
import { AuthCard } from "@/components/app/auth-card"
import { Button } from "@/components/ui/button"
import { Field, FieldError, FieldGroup, FieldLabel } from "@/components/ui/field"
import { Input } from "@/components/ui/input"
import { Spinner } from "@/components/ui/spinner"
import { api, ApiError } from "@/lib/api"
import type { LoadResult } from "@/lib/admin-data"
import { errorText } from "@/lib/errors"

export function LoginPage({ onSignedIn }: { onSignedIn: () => Promise<LoadResult> }) {
  const [secret, setSecret] = useState("")
  const [error, setError] = useState<string | null>(null)
  const [pending, setPending] = useState(false)
  // The secret was accepted but the relay's state did not load: trying
  // again only loads again. Posting the secret a second time would spend
  // another attempt against the sign-in rate limit for nothing.
  const [accepted, setAccepted] = useState(false)

  async function submit(e: FormEvent) {
    e.preventDefault()
    if (pending || (!secret && !accepted)) return
    setPending(true)
    if (!accepted) {
      setError(null)
      try {
        await api.login(secret)
      } catch (err) {
        setError(
          err instanceof ApiError && err.status === 401
            ? "That admin secret is not recognized."
            : errorText(err, "Sign-in failed. Try again.")
        )
        setPending(false)
        return
      }
    }
    // Signed in; the console opens once the relay's state has loaded. If
    // that fails, say so here rather than spin, and keep saying it while
    // the next try runs.
    const loaded = await onSignedIn()
    if (loaded.ok) {
      setSecret("")
      setAccepted(false)
      setError(null)
    } else if (loaded.error instanceof ApiError && loaded.error.status === 401) {
      // The session is not there after all: back to signing in.
      setAccepted(false)
      setError("The relay did not keep the sign-in. Sign in again.")
    } else {
      setAccepted(true)
      setError(errorText(loaded.error, "Signed in, but the relay’s state did not load. Try again."))
    }
    setPending(false)
  }

  return (
    <AuthCard
      title="Sign in to the relay"
      subtitle="Enter the admin secret configured for this relay."
      footer="rctl relay · sign-ins are rate-limited"
    >
      <form onSubmit={submit}>
        <FieldGroup className="gap-3">
          <Field data-invalid={!!error}>
            <FieldLabel htmlFor="secret">Admin secret</FieldLabel>
            <Input
              id="secret"
              type="password"
              autoComplete="current-password"
              autoFocus
              value={secret}
              aria-invalid={!!error}
              onChange={(e) => {
                setSecret(e.target.value)
                // Signed in already: the load error is still true.
                if (!accepted) setError(null)
              }}
              className="h-10"
            />
            {/* Reserved, so a message never pushes the button down. */}
            <div className="min-h-5">
              <FieldError>{error}</FieldError>
            </div>
          </Field>
          <Button
            type="submit"
            size="lg"
            className="h-11 w-full text-[14px]"
            disabled={(!secret && !accepted) || pending}
          >
            {pending && <Spinner />}
            {accepted ? (pending ? "Loading…" : "Try again") : pending ? "Signing in…" : "Sign in"}
          </Button>
        </FieldGroup>
      </form>
    </AuthCard>
  )
}
