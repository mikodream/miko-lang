// fib - Go twin of benchmarks/xlang/fib.miko.
//
// The depth and the round count both come from argv, matching the Miko side, and
// the depth varies by one on alternate rounds so the call is not loop-invariant.
// See the Miko file for why that matters (-O2 evaluates a constant-argument call
// once and lifts it out of the loop).
package main

import (
	"fmt"
	"os"
	"strconv"
)

func fib(n int64) int64 {
	if n <= 1 {
		return n
	}
	return fib(n-1) + fib(n-2)
}

func main() {
	n := int64(30)
	rounds := int64(1)
	if len(os.Args) >= 2 {
		parsed, err := strconv.ParseInt(os.Args[1], 10, 64)
		if err == nil {
			n = parsed
		}
	}
	if len(os.Args) >= 3 {
		parsed, err := strconv.ParseInt(os.Args[2], 10, 64)
		if err == nil {
			rounds = parsed
		}
	}

	var total int64
	for r := int64(0); r < rounds; r++ {
		total += fib(n + (r % 2))
	}
	fmt.Println(total)
}
