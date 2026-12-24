#!/usr/bin/env python3
# Dates each tracked file by its content. A checkout dates them all now, which a build restored
# from a cache takes for a change; a time from the content only moves when the file does.
import os, subprocess

os.chdir(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
for line in subprocess.check_output(["git", "ls-files", "-s", "-z"], text=True).split("\0")[:-1]:
    info, path = line.split("\t", 1)
    stamp = 1_000_000_000 + int(info.split()[1][:7], 16)
    os.utime(path, (stamp, stamp))
