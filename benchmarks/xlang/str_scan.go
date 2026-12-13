// str_scan - Go twin of benchmarks/xlang/str_scan.miko.
//
// The file is read at run time for the same reason as the Miko side: with a
// literal, the compiler sees the constant length and the per-byte cost stops
// depending on the string, which is the property being measured.
//
// Length is taken once into `n` before the scan, because calling len(s) inside the
// loop is O(1) in Go but the Miko side had a defect where it was not - and the
// benchmark's job is to compare the fast path against the fast path, with the
// regression caught by the ratio moving, not by one side being written badly.
package main

import (
	"fmt"
	"os"
	"strconv"
)

func main() {
	path := "benchmarks/str_scan.txt"
	scans := int64(20)
	if len(os.Args) >= 2 {
		path = os.Args[1]
	}
	if len(os.Args) >= 3 {
		parsed, err := strconv.ParseInt(os.Args[2], 10, 64)
		if err == nil {
			scans = parsed
		}
	}

	data, err := os.ReadFile(path)
	if err != nil {
		fmt.Fprintln(os.Stderr, "read failed:", err)
		os.Exit(1)
	}

	var total int64
	n := int64(len(data))
	for round := int64(0); round < scans; round++ {
		for i := int64(0); i < n; i++ {
			total += int64(data[i])
		}
	}

	fmt.Println(n)
	fmt.Println(total)
}
