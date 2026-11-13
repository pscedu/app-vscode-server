# VS Code Server

## What it is

Visual Studio Code running on a remote machine and opening in your browser. You
get the familiar editor — file explorer, tabs, search, syntax highlighting, an
integrated terminal — except the work happens wherever the container was
started, which may be a machine far larger than the one in front of you.

Your own files are simply there. The session opens in whichever directory you
launched it from, and anything you create or change is saved back to the same
place.

## Use cases

- Editing and running code on a cluster, close to large data that would be slow
  or impossible to move.
- Working from a laptop, a tablet, or a borrowed machine — anything with a
  browser will do, and nothing needs to be installed on it.
- Teaching and workshops, where every participant gets an identical environment.
- Trying a script interactively before submitting it as a batch job.

## What's included

- VS Code in the browser (code-server), at a fixed version.
- Python 3 with NumPy, pandas and Matplotlib, and the Python extension for
  editing and running scripts. `pip install` works in the terminal for the
  length of the session.
- A terminal inside the browser.
- A private, single-user session, reached through a link that only you have.

Deliberately not included: the Python debugger, and extensions beyond Python.
Extensions are built into the image, because compute nodes are often offline
and cannot reach an extension marketplace.

## Where it can run

- **On your own computer**, through Docker.
- **On a research cluster**, through Apptainer/Singularity, as an interactive
  job on a compute node.
- **Through a science gateway**, which handles starting the session and gives
  you the link to open.

It runs unprivileged and uses a single network port, which is what allows it to
run on shared systems under normal user accounts.

## Getting started

Start the container from the directory you want to work in. It prints a private
link; open that in a browser and VS Code appears. When you are finished, your
files are where you left them.

Through a gateway the link is handed to you directly, and there is nothing to
run by hand.

One thing worth knowing: nothing outside your working directory survives the
session. Editor settings and anything installed with `pip` start fresh each
time, so keep a `requirements.txt` in your project and install from it when you
start.
