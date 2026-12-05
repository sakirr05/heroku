# Reading an nginx access log from the shell

Five questions I actually needed answered on `lab1`, and the pipeline that
answers each. All output below is real, captured from `/var/log/nginx/access.log`
after generating traffic with a bash loop.

## The log format

nginx's default `combined` format puts one request on one line, space
separated. Knowing the field numbers is what makes `awk` usable:

```
127.0.0.1 - - [06/Dec/2026:01:39:50 +0530] "GET /admin HTTP/1.1" 404 153 "-" "curl/8.23.0"
   $1    $2 $3          $4          $5       $6    $7      $8     $9  $10  $11      $12
```

| Field | Meaning |
|-------|---------|
| `$1`  | client IP |
| `$4`  | timestamp, `[` included |
| `$6`  | HTTP method, `"` included |
| `$7`  | the path requested |
| `$9`  | status code |
| `$10` | bytes sent |
| `$12` | user agent |

The traffic was generated with a loop, which is the cheap way to get a log
worth reading:

```bash
for i in $(seq 1 40); do curl -s -o /dev/null localhost/; done
for i in $(seq 1 7);  do curl -s -o /dev/null localhost/missing-page; done
```

## Q1. Which URLs are most requested?

```bash
awk '{print $7}' /var/log/nginx/access.log | sort | uniq -c | sort -rn | head -5
```

```
     41 /
     25 /api/health
     12 /static/app.css
      7 /missing-page
      3 /admin
```

The `sort` before `uniq -c` is not optional. `uniq` only collapses lines that
are *adjacent*, so unsorted input gives nonsense counts. The second
`sort -rn` then ranks those counts numerically, highest first.

## Q2. What is the mix of status codes?

```bash
awk '{print $9}' /var/log/nginx/access.log | sort | uniq -c | sort -rn
```

```
     78 200
     10 404
```

This is the single most useful line for a quick health read: a sudden block of
`5xx` here is what `doctor` later learned to alert on.

## Q3. Which paths are 404ing, and how often?

```bash
awk '$9 == 404 {print $7}' /var/log/nginx/access.log | sort | uniq -c | sort -rn
```

```
      7 /missing-page
      3 /admin
```

`awk` filters and projects in one step — the condition before the braces
replaces a separate `grep`. Comparing `$9 == 404` numerically is safer than
`grep 404`, which would also match a path like `/errors/404.html` or a
response size of 404 bytes.

## Q4. How much data have we served?

```bash
awk '{bytes += $10} END {printf "%d requests, %.1f KiB served\n", NR, bytes/1024}' \
    /var/log/nginx/access.log
```

```
88 requests, 1.8 KiB served
```

`awk` accumulates across lines and `END` runs once after the last one. `NR` is
the number of records read, so this counts and sums in a single pass — no
`wc -l` needed.

## Q5. When did the traffic arrive, per minute?

```bash
cut -d: -f2,3 /var/log/nginx/access.log | sort | uniq -c | sort -rn | head -5
```

```
     88 01:39
```

The timestamp is `[06/Dec/2026:01:39:50 +0530]`, so splitting on `:` makes
field 1 the date, field 2 the hour and field 3 the minute. Taking fields 2 and 3
buckets every request into the minute it arrived. All 88 requests landed inside
one minute here, which is what a `for` loop with no sleep looks like.

## Bonus: tidying output with sed

```bash
awk '{print $1}' /var/log/nginx/access.log | sort | uniq -c | sort -rn | head -3 \
  | sed 's/^ *\([0-9]*\) \(.*\)/\2 made \1 requests/'
```

```
127.0.0.1 made 88 requests
```

`sed`'s capture groups swap the count and the address into a readable
sentence. One client only, because the traffic came from `curl` on the server
itself — real client variety arrives once nginx is proxying for apps.

## What I took from this

- `grep` finds lines, `awk` understands fields. Once a log is columnar, `awk`
  replaces a `grep | cut` pair.
- `sort | uniq -c | sort -rn` is the counting idiom, and the first `sort` is
  the part people forget.
- Every one of these pipelines became a check in `bin/doctor`: Q2 turned into
  the 5xx-rate check, and Q1 into the "is anyone actually hitting this app"
  sanity check.
