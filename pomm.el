;;; pomm.el --- Pomodoro and Third Time timers -*- lexical-binding: t -*-

;; Copyright (C) 2023 Korytov Pavel

;; Author: Korytov Pavel <thexcloud@gmail.com>
;; Maintainer: Korytov Pavel <thexcloud@gmail.com>
;; Version: 0.2.0
;; Package-Requires: ((emacs "27.1") (alert "1.2") (seq "2.22") (transient "0.3.0"))
;; Homepage: https://github.com/SqrtMinusOne/pomm.el
;; Published-At: 2021-11-05

;; This file is NOT part of GNU Emacs.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Implementation of two time management methods in Emacs: Pomodoro
;; and Third Time.
;; This implementation features:
;; - Managing the timer with transient.el
;; - Persistent state between Emacs sessions.
;;   So one could close & reopen Emacs without interruption the timer.
;;
;; Main entrypoints are: `pomm' for Pomodoro and `pomm-third-time' for
;; Third Time.
;;
;; Also take a look at README at
;; <https://github.com/SqrtMinusOne/pomm.el> for more information.

;;; Code:
(require 'alert)
(require 'seq)
(require 'eieio)
(require 'transient)

;; XXX optional dependency on org-clock
(declare-function org-clock-in-last "org-clock")
(declare-function org-clock-out "org-clock")
(defvar org-clock-current-task)

(defgroup pomm nil
  "Pomodoro and Third Time timers."
  :group 'tools)

(defcustom pomm-work-period 25
  "Number of minutes for a work period."
  :group 'pomm
  :type 'integer)

(defcustom pomm-short-break-period 5
  "Number of minutes for a break period."
  :group 'pomm
  :type 'integer)

(defcustom pomm-long-break-period 25
  "Number of minutes for a long break period."
  :group 'pomm
  :type 'integer)

(defcustom pomm-number-of-periods 4
  "Number of periods before a long break."
  :group 'pomm
  :type 'integer)

(defcustom pomm-short-break-message "Take a short break!"
  "Message for a start of a short break period."
  :group 'pomm
  :type 'string)

(defcustom pomm-long-break-message "Take a longer break!"
  "Message for a start of a long break period."
  :group 'pomm
  :type 'string)

(defcustom pomm-ask-before-long-break t
  "Ask the user whether to do a long break or stop the pomodoros."
  :group 'pomm
  :type 'boolean)

(defcustom pomm-ask-before-work nil
  "Ask the user whether to start a new pomodoro period."
  :group 'pomm
  :type 'boolean)

(defcustom pomm-manual-handoff nil
  "Wait for confirmation between work and short breaks.
At expiry, play the next period's sound once if `pomm-audio-enabled'
is non-nil and count overtime until you press n in `pomm'.  This
supersedes `pomm-ask-before-work' after short breaks.
Long breaks and Third Time are unaffected."
  :group 'pomm
  :type 'boolean)

(defcustom pomm-reset-context-on-iteration-end t
  "Whether to reset the context when the iteration ends."
  :group 'pomm
  :type 'boolean)

(defcustom pomm-work-message "Time for work!"
  "Message for a start of a work period."
  :group 'pomm
  :type 'string)

(defcustom pomm-state-file-location
  (locate-user-emacs-file "pomm")
  "Location of the pomm state file."
  :group 'pomm
  :type 'file)

(defcustom pomm-history-reset-hour 0
  "An hour on which the history will be reset.

Whenever the Pomodoro timer is initializing, it will try to read the
state file from `pomm-state-file-location'.  If there are records that
were made before this hour, they will be cleared, so that the history
contains records only from the current day."
  :group 'pomm
  :type 'integer)

(defcustom pomm-remaining-time-format "%m:%.2s"
  "Format the time remaining in the period.

The format is the same as in `format-seconds'"
  :group 'pomm
  :type 'string)

(defcustom pomm-csv-history-file nil
  "If non-nil, save timer history in a CSV format.

The parent directory has to exist!

A new entry is written whenever the timer changes status or kind
of period.  The format is as follows:
- timestamp
- status
- kind
- iteration
- context"
  :group 'pomm
  :type '(choice file (const nil)))

(defcustom pomm-csv-history-file-timestamp-format "%s"
  "Timestamp format in the csv file.

The format is the same as in `format-time-string'.  The default
one is the UNIX timestamp."
  :group 'pomm
  :type 'string)

(defcustom pomm-audio-player-executable (or (executable-find "afplay")
                                            (executable-find "aplay"))
  "Music player executable.

Necessary for playing sounds.  The program has to be able to play
.wav files with the invokation like <player> <file>.wav"
  :group 'pomm
  :type 'string)

(defcustom pomm-audio-enabled nil
  "Whether to play sounds.

The `poom-audio-player-executable' variable has to be set up.

`pomm-audio-files' stores settings on which sounds are to play on
a particular event."
  :group 'pomm
  :type 'boolean)

(defcustom pomm-audio-tick-enabled nil
  "Whether to play ticking sound."
  :group 'pomm
  :type 'boolean)

(defun pomm--get-sound-file-path (name)
  "Get path to the sound resource NAME.

When loading the package, `load-file-name' should point to the
location of this file, which means that resources folder should
be in the same directory.

If the file is evaluated interactively (for development purposes), the
`default-directory' variable is most likely the project root."
  (or (and load-file-name (concat (file-name-directory load-file-name) name))
      (concat default-directory name)))

(defcustom pomm-audio-files
  `((work . ,(pomm--get-sound-file-path "resources/bell.wav"))
    (tick . ,(pomm--get-sound-file-path "resources/tick.wav"))
    (short-break . ,(pomm--get-sound-file-path "resources/bell.wav"))
    (break . ,(pomm--get-sound-file-path "resources/bell.wav"))
    (long-break . ,(pomm--get-sound-file-path "resources/bell.wav"))
    (stop . ,(pomm--get-sound-file-path "resources/air_horn.wav")))
  "Paths to the sounds to play on various events.

Each element of the list is a cons cell, where:
- key is an event type
- value is either a path to the sound file or nil."
  :group 'pomm
  :options '(work tick break short-break long-break stop)
  :type '(alist :key-type (symbol :tag "Event")
                :value-type (choice (string :tag "Path")
                                    (const nil :tag "No sound"))))

(defcustom pomm-on-tick-hook nil
  "A hook to run on every tick when the timer is running."
  :group 'pomm
  :type 'hook)

(defcustom pomm-on-status-changed-hook nil
  "A hook to run on a status change."
  :group 'pomm
  :type 'hook)

(defcustom pomm-org-clock-in-immediately t
  "Run `org-clock-in-last' immediately after the break ends.

If nil, the clock in happens after the first command."
  :group 'pomm
  :type 'boolean)

(defvar pomm--state nil
  "The current state of the Pomodoro timer.

This is an alist with the following keys:
- status: either \\='stopped, \\='paused or \\='running
- current: an alist with a current period
- history: a list with history for today
- last-changed-time: a timestamp of the last change in status
- context: a string that describes the current task

\\='current is also an alist with the following keys:
- kind: either \\='short-break, \\='long-break or \\='work
- start-time: start timestamp
- effective-start-time: start timestamp, corrected for pauses
- iteration: number of the current Pomodoro iteration
- pending: next kind if waiting for a manual handoff

History is a list of alists with the following keys:
- kind: same as in current
- iteration
- start-time: start timestamp
- end-time: end timestamp
- paused-time: time spent in a paused state
- context: current context.")

(defvar pomm--timer nil
  "A variable for the pomm timer.")

(defvar pomm-current-mode-line-string ""
  "Current mode-line string of the pomodoro timer.

Updated by `pomm-update-mode-line-string'.")

(defun pomm--do-reset ()
  "Reset the pomodoro timer state."
  (interactive)
  (when pomm--timer
    (cancel-timer pomm--timer)
    (setq pomm--timer nil))
  ;; This is necessary to make the reset work with setf on the variable
  (setq pomm--state
        `((status . ,'stopped)
          (current . ,nil)
          (history . ,nil)
          (last-changed-time ,(time-convert nil 'integer)))
        pomm-current-mode-line-string "")
  (setf (alist-get 'status pomm--state) 'stopped)
  (run-hooks 'pomm-on-status-changed-hook))

(defun pomm--init-state ()
  "Initialize the Pomodoro timer state.

This function is meant to be executed only once, at the first
start of the timer."
  (add-hook 'pomm-on-status-changed-hook #'pomm--save-state)
  (add-hook 'pomm-on-status-changed-hook #'pomm--maybe-save-csv)
  (add-hook 'pomm-on-status-changed-hook #'pomm--dispatch-current-sound)
  (if (or (not (file-exists-p pomm-state-file-location))
          (not pomm-state-file-location))
      (pomm--do-reset)
    (with-temp-buffer
      (insert-file-contents pomm-state-file-location)
      (let ((data (buffer-substring (point-min) (point-max))))
        (if (not (string-empty-p data))
            (setq pomm--state (car (read-from-string data)))
          (pomm--do-reset)))))
  (pomm--cleanup-old-history)
  (when (eq (alist-get 'status pomm--state) 'running)
    (setq pomm--timer (run-with-timer 0 1 #'pomm--on-tick))))

(defun pomm--save-state ()
  "Save the current Pomodoro timer state."
  (when pomm-state-file-location
    (with-temp-file pomm-state-file-location
      (insert (prin1-to-string pomm--state)))))

(defun pomm--cleanup-old-history ()
  "Clear history of previous days from the Pomodoro timer."
  (let ((cleanup-time (decode-time)))
    (setf (decoded-time-second cleanup-time) 0
          (decoded-time-minute cleanup-time) 0
          (decoded-time-hour cleanup-time) pomm-history-reset-hour)

    (let ((cleanup-timestamp (time-convert (encode-time cleanup-time) 'integer)))
      (setf (alist-get 'history pomm--state)
            (seq-filter
             (lambda (item)
               (> (alist-get 'start-time item) cleanup-timestamp))
             (alist-get 'history pomm--state))))))

(defvar pomm--csv-time nil
  "Timestamp of the event being logged, before running status hooks.")

(defvar pomm--suppress-period-sound nil
  "Non-nil when a status change should not replay a period's sound.")

(defun pomm--run-status-hooks (&optional event)
  "Run status hooks with the recorded time for manual transitions.
EVENT is `handoff' for a confirmation or `resume' after a pause."
  (let* ((current (alist-get 'current pomm--state))
         (kind (alist-get 'kind current))
         (manual (or pomm-manual-handoff (alist-get 'pending current)
                     (eq event 'handoff)))
         (pomm--csv-time (and manual (alist-get 'last-changed-time pomm--state)))
         (pomm--suppress-period-sound
          (and manual (memq event '(handoff resume))
               (not (eq kind 'long-break)))))
    (run-hooks 'pomm-on-status-changed-hook)
    (when (and manual (not (eq kind 'long-break)))
      (let ((period (if (eq kind 'work) "Work" "Short break")))
        (pcase (alist-get 'status pomm--state)
          ('stopped (message "[Pomm] Timer stopped."))
          ('paused (message "[Pomm] %s paused." period))
          ('running
           (if (or (eq event 'resume) (and (eq event 'handoff) (eq kind 'work)))
               (message "[Pomm] %s resumed." period)
             (message "[Pomm] %s started." period))))))))

(defun pomm--maybe-save-csv ()
  "Write down the current state of the time to csv history.

Set `pomm-csv-history-file' to customize the file location.  If the
variable doesn't exist, function does nothing."
  (when pomm-csv-history-file
    (unless (file-exists-p pomm-csv-history-file)
      (with-temp-file pomm-csv-history-file
        (insert "timestamp,status,period,iteration,context\n")))
    (write-region
     (format "%s,%s,%s,%d,%s\n"
             (format-time-string pomm-csv-history-file-timestamp-format
                                 pomm--csv-time)
             (symbol-name (alist-get 'status pomm--state))
             (symbol-name (alist-get 'kind (alist-get 'current pomm--state)))
             (or (alist-get 'iteration (alist-get 'current pomm--state)) 0)
             (or (alist-get 'context pomm--state) ""))
     nil pomm-csv-history-file 'append 1)))

(transient-define-prefix pomm-reset ()
  ["Are you sure you want to reset the Pomodoro timer?"
   ("y" "Yes" pomm--do-reset)
   ("n" "No" transient-quit-one)])

(defun pomm--maybe-play-sound (kind)
  "Play a sound of KIND.

KIND is a key of `pomm-audio-files'.  The variable
`pomm-audio-enabled' should be set to true, and the corresponding
value of the `pomm-audio-files' should be a path to the file
which can be played by `pomm-audio-player-executable'."
  (when pomm-audio-enabled
    (unless pomm-audio-player-executable
      (error "No audio player executable! Set 'pomm-audio-player-executable'")
      (setq pomm-audio-enabled nil))
    (when-let ((play-sound (or (not (eq 'tick kind)) pomm-audio-tick-enabled))
               (sound (alist-get kind pomm-audio-files)))
      (start-process
       "pomm-audio-player"
       nil
       pomm-audio-player-executable
       sound))))

(defun pomm--dispatch-current-sound ()
  "Dispatch an appropriate sound for the current state of the timer."
  (cond
   ((eq (alist-get 'status pomm--state) 'stopped)
    (pomm--maybe-play-sound 'stop))
   ((and (eq (alist-get 'status pomm--state) 'running)
         (not pomm--suppress-period-sound))
    (pomm--maybe-play-sound
     (alist-get 'kind (alist-get 'current pomm--state))))))

(defun pomm--dispatch-notification (kind)
  "Dispatch a notification about a start of a period.

KIND is the same as in `pomm--state'"
  (alert
   (pcase kind
     ((or 'break 'short-break) pomm-short-break-message)
     ('long-break pomm-long-break-message)
     ('work pomm-work-message))
   :title "Pomodoro"))

(defun pomm--new-iteration ()
  "Start a new iteration of the Pomodoro timer."
  (let ((now (time-convert nil 'integer)))
    (setf (alist-get 'current pomm--state)
          `((kind . work)
            (start-time . ,now)
            (effective-start-time . ,now)
            ;; Maximum iteration in history + 1 or 0
            (iteration . ,(1+ (seq-max
                               (cons 0
                                     (mapcar
                                      (lambda (h) (alist-get 'iteration h))
                                      (alist-get 'history pomm--state)))))))
          (alist-get 'last-changed-time pomm--state) now
          (alist-get 'status pomm--state) 'running))
  (unless pomm-manual-handoff
    (pomm--dispatch-notification 'work)))

(defun pomm--get-kind-length (kind)
  "Get the length of a period of type KIND in seconds."
  (* 60
     (pcase kind
       ('short-break pomm-short-break-period)
       ('long-break pomm-long-break-period)
       ('work pomm-work-period)
       (_ 0))))

(defun pomm--store-current-to-history (&optional ended-at)
  "Store the current period in history, ending at ENDED-AT or now."
  (let* ((current (alist-get 'current pomm--state))
         (current-kind (alist-get 'kind current))
         (current-iteration (alist-get 'iteration current))
         (start-time (alist-get 'start-time current))
         (end-time (or ended-at (time-convert nil 'integer)))
         ;; A pending period can exceed its target.  Only subtract pauses,
         ;; including an unfinished one if the user stops while paused.
         (paused-time
          (if (alist-get 'pending current)
              (+ (- (alist-get 'effective-start-time current) start-time)
                 (if (eq (alist-get 'status pomm--state) 'paused)
                     (- end-time (alist-get 'last-changed-time pomm--state))
                   0))
            (- end-time start-time (pomm--get-kind-length current-kind))))
         (context (alist-get 'context pomm--state)))
    (push `((kind . ,current-kind)
            (iteration . ,current-iteration)
            (start-time . ,start-time)
            (end-time . ,end-time)
            (paused-time . ,paused-time)
            (context . ,context))
          (alist-get 'history pomm--state))))

(defun pomm--next-kind ()
  "Return the next kind of period without ending the current one."
  (let* ((current (alist-get 'current pomm--state))
         (iteration (alist-get 'iteration current)))
    (cond
     ((not (eq (alist-get 'kind current) 'work)) 'work)
     ((>= (1+ (seq-count
               (lambda (item)
                 (and (= (alist-get 'iteration item) iteration)
                      (eq 'work (alist-get 'kind item))))
               (alist-get 'history pomm--state)))
          pomm-number-of-periods)
      'long-break)
     (t 'short-break))))

(defun pomm--switch-to-next (next-kind &optional confirmed-at)
  "Switch to NEXT-KIND, optionally at manual confirmation time CONFIRMED-AT."
  (let* ((current (alist-get 'current pomm--state))
         (iteration (alist-get 'iteration current))
         (next-iteration (if (eq (alist-get 'kind current) 'long-break)
                             (1+ iteration)
                           iteration)))
    (pomm--store-current-to-history confirmed-at)
    (if (or
         (and (eq next-kind 'long-break)
              pomm-ask-before-long-break
              (not (y-or-n-p "Start a long break (y) or end the pomodoros (n)? ")))
         (and (eq next-kind 'work)
              (not confirmed-at)
              pomm-ask-before-work
              (not (y-or-n-p "Start a pomodoro (y) or end the pomodoros (n)? "))))
        (progn
          (setf (alist-get 'current pomm--state) nil)
          (setf (alist-get 'status pomm--state) 'stopped))
      (let ((start (or confirmed-at (time-convert nil 'integer))))
        (setf (alist-get 'current pomm--state)
              `((kind . ,next-kind)
                (start-time . ,start)
                (effective-start-time . ,start)
                (iteration . ,next-iteration)))
        (if confirmed-at
            (setf (alist-get 'last-changed-time pomm--state) start)
          (pomm--dispatch-notification next-kind))))
    (pomm--save-state)
    (if confirmed-at
        (pomm--run-status-hooks 'handoff)
      (run-hooks 'pomm-on-status-changed-hook))
    (when (and (eq next-kind 'long-break) pomm-reset-context-on-iteration-end)
      (setf (alist-get 'context pomm--state) nil))))

(defun pomm--pending-handoff ()
  "Return the pending next kind when the timer is running."
  (and (eq (alist-get 'status pomm--state) 'running)
       (alist-get 'pending (alist-get 'current pomm--state))))

(defun pomm-confirm-handoff ()
  "Start the pending break or work period now."
  (interactive)
  (let ((next-kind (pomm--pending-handoff)))
    (unless next-kind
      (user-error "No pending transition on a running timer"))
    (pomm--switch-to-next next-kind (time-convert nil 'integer))))

(defun pomm--await-handoff (next-kind)
  "Mark NEXT-KIND pending without running status hooks for CSV or Org."
  (setf (alist-get 'pending (alist-get 'current pomm--state)) next-kind)
  (pomm--save-state)
  (pomm--maybe-play-sound next-kind)
  ;; Refresh both the visible action and its key binding at expiry.
  (when (and (fboundp 'transient-active-prefix)
             (transient-active-prefix 'pomm-transient))
    (transient--refresh-transient))
  (if (eq next-kind 'work)
      (message "[Pomm] Short break is in overtime. Press n in M-x pomm to resume work.")
    (message "[Pomm] Work is in overtime. Press n in M-x pomm to start a break.")))

(defun pomm--check-expiry ()
  "Handle expiry once, keeping a pending period active until confirmed."
  (let ((current (alist-get 'current pomm--state))
        (remaining (pomm--get-time-remaning)))
    (when (and (<= remaining 0) (not (alist-get 'pending current)))
      (let ((next-kind (pomm--next-kind)))
        (cond
         ((and pomm-manual-handoff
               (not (eq (alist-get 'kind current) 'long-break))
               (not (eq next-kind 'long-break)))
          (pomm--await-handoff next-kind))
         ;; Preserve the strict deadline for automatic switches.
         ((< remaining 0) (pomm--switch-to-next next-kind)))))))

(defun pomm--on-tick ()
  "A function to execute on each timer tick."
  (pcase (alist-get 'status pomm--state)
    ('stopped (when pomm--timer
                (cancel-timer pomm--timer)
                (setq pomm--timer nil)))
    ('paused nil)
    ('running
     (progn
       (pomm--check-expiry)
       (run-hooks 'pomm-on-tick-hook)
       (when (eq (alist-get 'kind (alist-get 'current pomm--state)) 'work)
         (pomm--maybe-play-sound 'tick))))))

(defun pomm--get-time-remaning ()
  "Get time remaining in the current pomodoro period.

The formula is:
\(effective-start-time + length\) - now + paused-time,
where paused-time is 0 if status is not \\='paused, otherwise:
paused-time := now - last-changed-time"
  (+
   (+ (or (alist-get 'effective-start-time (alist-get 'current pomm--state)) 0)
      (pomm--get-kind-length
       (alist-get 'kind (alist-get 'current pomm--state))))
   (- (time-convert nil 'integer))
   (if (eq (alist-get 'status pomm--state) 'paused)
       (+ (-
           (time-convert nil 'integer)
           (alist-get 'last-changed-time pomm--state)))
     0)))

(defun pomm--format-time-left ()
  "Format the countdown or positive overtime for the current period."
  (let ((remaining (pomm--get-time-remaning)))
    (if (alist-get 'pending (alist-get 'current pomm--state))
        (concat "+" (format-seconds pomm-remaining-time-format
                                    (max 0 (- remaining))))
      (format-seconds pomm-remaining-time-format remaining))))

(defun pomm-format-mode-line ()
  "Format a string for the mode line."
  (let ((current-status (alist-get 'status pomm--state)))
    (if (or (eq current-status 'stopped) (not (alist-get 'current pomm--state)))
        ""
      (let ((current-kind (alist-get 'kind (alist-get 'current pomm--state))))
        (format "[%s] %s "
                (concat
                 (symbol-name current-kind)
                 (if (eq current-status 'paused)
                     ":paused"
                   ""))
                (pomm--format-time-left))))))

(defun pomm-update-mode-line-string ()
  "Update the modeline string for the pomodoro timer.

This sets the variable `pomm-current-mode-line-string' with a value
from `pomm-format-mode-line'.  This is made so to minimize the load on
the modeline, because otherwise the updates may be quite frequent.

To add this to the modeline, activate the `pomm-mode-line-mode'
minor mode."
  (setq pomm-current-mode-line-string (pomm-format-mode-line)))

(define-minor-mode pomm-mode-line-mode
  "Global minor mode for displaying the pomodoro timer status in the modeline."
  :require 'pomm
  :global t
  :group 'pomm
  :after-hook
  (progn
    (if pomm-mode-line-mode
        (progn
          (add-to-list 'mode-line-misc-info '(:eval pomm-current-mode-line-string))
          (add-hook 'pomm-on-tick-hook #'pomm-update-mode-line-string)
          (add-hook 'pomm-on-tick-hook #'force-mode-line-update)
          (add-hook 'pomm-on-status-changed-hook #'pomm-update-mode-line-string)
          (add-hook 'pomm-on-status-changed-hook #'force-mode-line-update))
      (setq mode-line-misc-info (delete '(:eval pomm-current-mode-line-string) mode-line-misc-info))
      (remove-hook 'pomm-on-tick-hook #'pomm-update-mode-line-string)
      (remove-hook 'pomm-on-tick-hook #'force-mode-line-update)
      (remove-hook 'pomm-on-status-changed-hook #'pomm-update-mode-line-string)
      (remove-hook 'pomm-on-status-changed-hook #'force-mode-line-update))))

(defvar pomm--sync-org-clock-was-stopped nil
  "If t, `pomm--sync-org-clock' had stopped `org-clock.")

(defun pomm--org-clock-in-last-after-action ()
  "Run `org-clock-in-last' after some action by the user.

This exists because I sometimes return to PC after a the break ends."
  (add-hook 'post-command-hook #'pomm--org-clock-in-last-and-remove-from-hook))

(defun pomm--org-clock-in-last-and-remove-from-hook ()
  "Run `org-clock-in-last' and remove self from the `post-command-hook'."
  (org-clock-in-last)
  (remove-hook 'post-command-hook #'pomm--org-clock-in-last-and-remove-from-hook))

(defun pomm--sync-org-clock ()
  "Sync org-clock with the pomodoro timer."
  (let* ((status (alist-get 'status pomm--state))
         (kind (alist-get 'kind (alist-get 'current pomm--state)))
         (active-p (and (eq kind 'work)
                        (eq status 'running)))
         (resume-next-time-p (not (eq status 'stopped))))
    (cond
     ((and active-p (not org-clock-current-task)
           pomm--sync-org-clock-was-stopped)
      (if pomm-org-clock-in-immediately
          (org-clock-in-last)
        (pomm--org-clock-in-last-after-action)))
     ((and (not active-p) org-clock-current-task)
      (org-clock-out)
      (setq pomm--sync-org-clock-was-stopped resume-next-time-p)))))

;;;###autoload
(defun pomm-start ()
  "Start or continue the pomodoro timer.

- If the timer is not initialized, initialize the state.
- If the timer is stopped, start a new iteration.
- If the timer is paused, unpause the timer."
  (interactive)
  (unless pomm--state
    (pomm--init-state))
  (pcase (alist-get 'status pomm--state)
    ('stopped
     (pomm--new-iteration)
     (pomm--run-status-hooks))
    ('paused
     (let ((now (time-convert nil 'integer)))
       (cl-incf (alist-get 'effective-start-time (alist-get 'current pomm--state))
                (- now (alist-get 'last-changed-time pomm--state)))
       (setf (alist-get 'status pomm--state) 'running
             (alist-get 'last-changed-time pomm--state) now))
     (pomm--run-status-hooks 'resume))
    ('running
     (message "The timer is running!")
     (unless (or pomm-manual-handoff (pomm--pending-handoff))
       (run-hooks 'pomm-on-status-changed-hook))))
  (unless pomm--timer
    (setq pomm--timer (run-with-timer 0 1 'pomm--on-tick))))

(defun pomm-set-context ()
  "Set the current context for the pomodoro timer."
  (interactive)
  (setf (alist-get 'context pomm--state)
        (prin1-to-string (read-minibuffer "Context: " (current-word)))))

;;;###autoload
(defun pomm-start-with-context ()
  "Prompt for context and call `pomm-start'."
  (interactive)
  (pomm-set-context)
  (pomm-start))

(defun pomm-stop ()
  "Stop the current iteration of the pomodoro timer."
  (interactive)
  (if (eq (alist-get 'status pomm--state) 'stopped)
      (message "The timer is already stopped!")
    (let ((now (time-convert nil 'integer)))
      (pomm--store-current-to-history now)
      (setf (alist-get 'status pomm--state) 'stopped
            (alist-get 'current pomm--state) nil
            (alist-get 'last-changed-time pomm--state) now))
    (pomm--run-status-hooks)
    (when pomm-reset-context-on-iteration-end
      (setf (alist-get 'context pomm--state) nil))))

(defun pomm-pause ()
  "Pause the pomodoro timer."
  (interactive)
  (if (eq (alist-get 'status pomm--state) 'running)
      (progn
        (setf (alist-get 'status pomm--state) 'paused
              (alist-get 'last-changed-time pomm--state) (time-convert nil 'integer))
        (pomm--run-status-hooks))
    (message "The timer is not running!")))

;;;; Transient
(transient-define-infix pomm--set-short-break-period ()
  :class 'transient-lisp-variable
  :variable 'pomm-short-break-period
  :key "-s"
  :description "Short break period (minutes):"
  :reader (lambda (&rest _)
            (read-number "Number of minutes for a short break period: "
                         pomm-short-break-period)))

(transient-define-infix pomm--set-long-break-period ()
  :class 'transient-lisp-variable
  :variable 'pomm-long-break-period
  :key "-l"
  :description "Long break period (minutes):"
  :reader (lambda (&rest _)
            (read-number "Number of minutes for a long break period: "
                         pomm-long-break-period)))

(transient-define-infix pomm--set-work-period ()
  :class 'transient-lisp-variable
  :variable 'pomm-work-period
  :key "-w"
  :description "Work period (minutes):"
  :reader (lambda (&rest _)
            (read-number "Number of minutes for a work period: "
                         pomm-work-period)))

(transient-define-infix pomm--set-number-of-periods ()
  :class 'transient-lisp-variable
  :variable 'pomm-number-of-periods
  :key "-p"
  :description "Number of work periods before long break: "
  :reader (lambda (&rest _)
            (read-number "Number of work periods before a long break:"
                         pomm-number-of-periods)))

(defclass pomm--transient-lisp-variable-switch (transient-switch)
  ((transient :initform t)
   (variable :initarg :variable)))

(cl-defmethod transient-init-value ((obj pomm--transient-lisp-variable-switch))
  "Initialize the value for the `pomm--transient-lisp-variable-switch'.

OBJ is an instance of the class."
  (oset obj value
        (symbol-value (oref obj variable))))

(cl-defmethod transient-infix-read ((obj pomm--transient-lisp-variable-switch))
  "Toggle the value of the `pomm--transient-lisp-variable-switch'.

This changes both the value of the variable and the value of the class.

OBJ is an instance of the class."
  (oset obj value
        (set (oref obj variable)
             (not (symbol-value (oref obj variable))))))

(transient-define-infix pomm--set-reset-context-on-iteration-end ()
  :class 'pomm--transient-lisp-variable-switch
  :variable 'pomm-reset-context-on-iteration-end
  :argument "--context-reset"
  :key "-r"
  :description "Reset the context on the interation end")

(defclass pomm--set-context-infix (transient-variable)
  ((transient :initform 'transient--do-call)
   (always-read :initform t)))

(cl-defmethod transient-init-value ((_ pomm--set-context-infix))
  "Initialize the value of the context infix from `pomm-state'."
  (alist-get 'context pomm--state))

(cl-defmethod transient-infix-set ((_ pomm--set-context-infix) value)
  "Update `pomm-state' with VALUE from the context infix."
  (setf (alist-get 'context pomm--state) value))

(cl-defmethod transient-prompt ((_ pomm--set-context-infix))
  "Return the prompt text for the context infix."
  "Set context: ")

(cl-defmethod transient-format-value ((_ pomm--set-context-infix))
  "Format value for the context infix."
  (propertize (if-let (val (alist-get 'context pomm--state))
                  (prin1-to-string val)
                "unset")
              'face 'transient-value))

(transient-define-infix pomm--set-context ()
  :class 'pomm--set-context-infix
  :key "-c"
  :description "Context:")

(defclass pomm--transient-current (transient-suffix)
  ((transient :initform t))
  "A transient class to display the current state of the timer.")

(cl-defmethod transient-init-value ((_ pomm--transient-current))
  "A dummy method for `pomm--transient-current'.

The class doesn't actually have any value, but this is necessary for transient."
  nil)

(defun pomm--get-kind-face (kind)
  "Get a face for a KIND of period.

KIND is the same as in `pomm--state'"
  (pcase kind
    ('work 'success)
    ('short-break 'warning)
    ('long-break 'error)))

(cl-defmethod transient-format ((_ pomm--transient-current))
  "Format the state of the pomodoro timer."
  (let ((status (alist-get 'status pomm--state)))
    (if (or (eq 'stopped status) (not (alist-get 'current pomm--state)))
        "The timer is not running"
      (let* ((kind (alist-get 'kind (alist-get 'current pomm--state)))
             (effective-start-time (alist-get 'effective-start-time (alist-get 'current pomm--state)))
             (start-time (alist-get 'start-time (alist-get 'current pomm--state)))
             (iteration (alist-get 'iteration (alist-get 'current pomm--state)))
             (kind-length (pomm--get-kind-length kind)))
        (concat
         (format "Iteration #%d. " iteration)
         "State: "
         (propertize
          (upcase (symbol-name kind))
          'face
          (pomm--get-kind-face kind))
         (if (eq status 'paused)
             (propertize
              " [PAUSED]"
              'face 'warning)
           "")
         ". Started at: "
         (propertize
          (format-time-string "%H:%M:%S" (seconds-to-time start-time))
          'face 'success)
         (if (alist-get 'pending (alist-get 'current pomm--state))
             (format ". Overtime: %s. Target: " (pomm--format-time-left))
           ". Estimated end time: ")
         (propertize
          (format-time-string "%H:%M:%S"
                              (seconds-to-time (+ effective-start-time kind-length)))
          'face 'success))))))

(defclass pomm--transient-history (transient-suffix)
  ((transient :initform t))
  "A transient class to display the history of the pomodoro timer.")

(cl-defmethod transient-init-value ((_ pomm--transient-history))
  "A dummy method for `pomm--transient-history'.

The class doesn't actually have any value, but this is necessary for transient."
  nil)

(cl-defmethod transient-format ((_ pomm--transient-history))
  "Format the history list for the transient buffer."
  (if (not (alist-get 'history pomm--state))
      "No history yet"
    (let ((previous-iteration 1000))
      (mapconcat
       (lambda (item)
         (let ((kind (alist-get 'kind item))
               (iteration (alist-get 'iteration item))
               (start-time (alist-get 'start-time item))
               (end-time (alist-get 'end-time item))
               (context (alist-get 'context item)))
           (concat
            (if (< iteration previous-iteration)
                (let ((is-first (= previous-iteration 1000)))
                  (setq previous-iteration iteration)
                  (if is-first
                      ""
                    "\n"))
              "")
            (format "[%02d] " iteration)
            (propertize
             (format "%12s  " (upcase (symbol-name kind)))
             'face (pomm--get-kind-face kind))
            (format-time-string "%H:%M" (seconds-to-time start-time))
            "-"
            (format-time-string "%H:%M" (seconds-to-time end-time))
            (if context
                (format " : %s" (propertize context 'face 'transient-value))
              ""))))
       (alist-get 'history pomm--state)
       "\n"))))

(transient-define-infix pomm--transient-history-suffix ()
  :class 'pomm--transient-history
  ;; A dummy key. Seems to be necessary for transient.
  ;; Just don't press ~ while in the buffer.
  :key "~~1")

(transient-define-infix pomm--transient-current-suffix ()
  :class 'pomm--transient-current
  :key "~~2")

(defun pomm--transient-update ()
  "Noop."
  ;; I can't figure out why a lambda in the transient doesn't work
  ;; when the package is loaded.
  (interactive))

(transient-define-prefix pomm-transient ()
  :refresh-suffixes t
  ["Timer settings"
   (pomm--set-short-break-period)
   (pomm--set-long-break-period)
   (pomm--set-work-period)
   (pomm--set-number-of-periods)]
  ["Context settings"
   (pomm--set-context)
   (pomm--set-reset-context-on-iteration-end)]
  ["Commands"
   :class transient-row
   ("s" "Start the timer" pomm-start :transient t)
   ("S" "Stop the timer" pomm-stop :transient t)
   ("p" "Pause the timer" pomm-pause :transient t)
   ("R" "Reset" pomm-reset :transient t)
   ("u" "Update" pomm--transient-update :transient t)
   ("q" "Quit" transient-quit-one)]
  [:if pomm--pending-handoff
   ("n" pomm-confirm-handoff
    :description (lambda ()
                   (if (eq (pomm--pending-handoff) 'work)
                       "Resume work"
                     "Start break"))
    :transient t)]
  ["Status"
   (pomm--transient-current-suffix)]
  ["History"
   (pomm--transient-history-suffix)])

;;;###autoload
(defun pomm ()
  "A Pomodoro technique timer.

This command initializes the timer and triggers the transient buffer.

The timer can have 3 states:
- Stopped.
  Can be started with \\='s' or `pomm-start'.  A new iteration of the
  timer will be started.
- Paused.
  Can be continuted with \\='s' / `pomm-start' or stopped competely with
  \\='S' / `pomm-stop'.
- Running.
  Can be paused with \\='p' / `pomm-pause' or stopped with \\='S' /
  `pomm-stop'.  With `pomm-manual-handoff' enabled, press \\='n'
  to confirm a pending switch between work and a short break.

The timer supports setting \"context\", for example, a task on which
you're working on.  It can be set with \\='-c' or `pomm-set-context'.
This is useful together with CSV logging, which is enabled if
`pomm-csv-history-file' is non-nil.

Enable `pomm-mode-line-mode' to display the timer state in the
modeline."
  (interactive)
  (unless pomm--state
    (pomm--init-state))
  (call-interactively #'pomm-transient))

(provide 'pomm)
;;; pomm.el ends here
