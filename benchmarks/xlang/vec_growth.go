// vec_growth - Go twin of benchmarks/xlang/vec_growth.miko.
//
// make with capacity 0 forces the same doubling the Miko side goes through:
// append reallocates as the slice grows. Reserving up front would remove the thing
// being measured, so capacity is deliberately not set to n.
package main

import (
	"fmt"
	"os"
	"strconv"
)

func main() {
	n := int64(200000)
	if len(os.Args) >= 2 {
		parsed, err := strconv.ParseInt(os.Args[1], 10, 64)
		if err == nil {
			n = parsed
		}
	}

	xs := make([]int64, 0)
	for i := int64(0); i < n; i++ {
		xs = append(xs, i)
	}

	var total int64
	k := int64(len(xs))
	for j := int64(0); j < k; j++ {
		total += xs[j]
	}

	fmt.Println(k)
	fmt.Println(total)
}
