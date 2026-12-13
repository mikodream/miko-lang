# tools/lib/miko-xlang-ratio.ps1 - the one place a ratio is computed, and the one
# place "this number means nothing" is decided.
#
# Why a function rather than an inline division
# ---------------------------------------------
# `0 / 0` in IEEE-754 is NaN, and NaN compares false against everything: both
# `$ratio -gt 2.0` and `$ratio -le 2.0` are false. A threshold written as
#
#     if ($ratio -lt 2.0) { ...fail... }
#
# therefore falls into the else branch and reports PASS on a NaN. That is not
# hypothetical - it is the exact shape of "a timing of 0 ms was read as a very fast
# program", which is what a broken stopwatch produces.
#
# Keeping the predicate in one function closes that hole at a single point instead
# of relying on every consumer remembering to test for NaN.
#
# The two degenerate inputs this guards against, both seen or nearly seen in this
# project:
#   - a timer that returned 0 (a nonexistent binary measured as "the fastest ever")
#   - a size edited down so the workload is below the timer's resolution
#
# Discipline: a ratio that cannot be computed is an instrument failure, never a
# verdict about the code.

# Kin = Ok | Degenerate. Reason is always populated when Kind is Degenerate, because
# a failure that does not say why costs the reader more than it cost to write.
function Get-MikoXlangRatio {
    <#
    .SYNOPSIS
    Divide two measurements, refusing to produce a meaningless number.
    .DESCRIPTION
    Returns an object with Kind ('Ok' or 'Degenerate'), Value, and Reason.
    Never returns NaN or Infinity: both are reported as Degenerate.
    #>
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Numerator,
        [Parameter(Mandatory)][AllowNull()][object]$Denominator,
        [string]$What = 'ratio'
    )

    if ($null -eq $Numerator -or $null -eq $Denominator) {
        return [pscustomobject]@{
            Kind   = 'Degenerate'
            Value  = 0
            Reason = "$What : a measurement is missing (numerator=$Numerator denominator=$Denominator)"
        }
    }

    $n = [double]$Numerator
    $d = [double]$Denominator

    # NaN has the property that it is not equal to itself. That is a portable test:
    # it does not depend on [double]::IsNaN being available or on culture settings.
    if ($n -ne $n -or $d -ne $d) {
        return [pscustomobject]@{
            Kind   = 'Degenerate'
            Value  = 0
            Reason = "$What : a measurement is NaN"
        }
    }
    if ([double]::IsInfinity($n) -or [double]::IsInfinity($d)) {
        return [pscustomobject]@{
            Kind   = 'Degenerate'
            Value  = 0
            Reason = "$What : a measurement is infinite"
        }
    }
    if ($d -le 0) {
        return [pscustomobject]@{
            Kind   = 'Degenerate'
            Value  = 0
            Reason = "$What : denominator is $d ms, which is not a duration"
        }
    }
    if ($n -le 0) {
        return [pscustomobject]@{
            Kind   = 'Degenerate'
            Value  = 0
            Reason = "$What : numerator is $n ms, which is not a duration"
        }
    }

    return [pscustomobject]@{
        Kind   = 'Ok'
        Value  = $n / $d
        Reason = ''
    }
}

# The resolution guard that does not depend on any injection.
#
# A timer can be perfectly honest and still be measuring nothing, if the workload is
# close to the tick size. This is the check for that case; the -InjectZeroTimings
# switch is the check for a timer that lies outright. They guard different failures
# and neither replaces the other.
#
# The floor is expressed in ticks rather than milliseconds so it follows the actual
# clock: Stopwatch.Frequency is 10 000 000 on this host (100 ns), but that is a fact
# about the machine, not about the standard library.
$script:MikoXlangResolutionTicks = 1000   # 1000 ticks = 0.1 ms at 100 ns/tick

function Test-MikoXlangResolution {
    <#
    .SYNOPSIS
    Is this measurement far enough above the timer's tick to mean anything?
    #>
    param(
        [Parameter(Mandatory)][double]$MedianMs,
        [string]$Label = 'measurement'
    )

    $tickMs = 1000.0 / [System.Diagnostics.Stopwatch]::Frequency
    $tickNs = 1e9 / [System.Diagnostics.Stopwatch]::Frequency
    $thresholdMs = $script:MikoXlangResolutionTicks * $tickMs
    if ($MedianMs -lt $thresholdMs) {
        # "within N digits" is the phrasing that makes the absurdity visible: a
        # measurement that is 3 digits above the tick is not a fast program, it is a
        # broken instrument. A bare "0.04 ms" reads as fast; this does not.
        $digits = if ($MedianMs -gt 0) { [math]::Floor([math]::Log10($MedianMs / $tickMs)) } else { 0 }
        return [pscustomobject]@{
            Ok     = $false
            Reason = ("BELOW-RESOLUTION: {0} median {1:N4} ms is {2:N0} ticks of the {3:N0} ns clock - within {4:N0} digit(s)" -f `
                    $Label, $MedianMs, ($MedianMs / $tickMs), $tickNs, $digits)
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}
