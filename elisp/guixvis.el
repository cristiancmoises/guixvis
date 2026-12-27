;;; guixvis.el --- Browse Guix packages from Emacs  -*- lexical-binding: t; -*-

;; Copyright © 2026 Cristian Cezar Moisés <cristiancmoises@users.noreply.github.com>

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Version: 0.11.0
;; Package-Requires: ((emacs "27.1"))

;;; Commentary:

;; guixvis is an interactive package explorer and dependency visualizer for
;; GNU Guix — a terminal UI plus a local web interface; see
;; <https://codeberg.org/berkeley/guixvis>.
;;
;; `guixvis' opens the terminal interface and `guixvis-web' opens a browser.
;; Start "guixvis web", then use `guixvis-search' for asynchronous native
;; browsing.  RET opens package details; w copies a Guix command for review.
;; This library never installs or removes packages.  The native buffers use
;; your current Emacs theme and need no packages beyond bundled libraries.
;; `guixvis-popup-install' adds the terminal and browser commands to the
;; `guix' popup when Emacs-Guix is installed:
;;
;;   (require 'guixvis)
;;   (guixvis-popup-install)

;;; Code:

(require 'browse-url)
(require 'button)
(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'tabulated-list)
(require 'term)
(require 'url)
(require 'url-http)
(require 'url-parse)

(autoload 'guixvis-graph "guixvis-graph"
  "Open a native Guixvis dependency graph." t)
(autoload 'guixvis-graph-at-point "guixvis-graph"
  "Open a native graph for the exact package at point." t)

(defvar url-http-response-status)
(defvar url-http-end-of-headers)

(defgroup guixvis nil
  "Run the guixvis package explorer from Emacs."
  :group 'tools
  :prefix "guixvis-")

(defcustom guixvis-program
  (or (executable-find "guixvis") "guixvis")
  "Name of the \"guixvis\" executable.
Set this to the full file name when guixvis is not on `exec-path'."
  :type 'string
  :group 'guixvis)

(defcustom guixvis-arguments nil
  "Additional arguments passed to `guixvis-program'."
  :type '(repeat string)
  :group 'guixvis)

(defcustom guixvis-web-url "http://127.0.0.1:8787"
  "Loopback URL of the service started with \"guixvis web\".
Use HTTP or HTTPS with 127.0.0.1, localhost, or [::1], and an optional port.
Credentials, paths, queries, and fragments are not accepted."
  :type 'string
  :group 'guixvis)

(defcustom guixvis-search-limit 100
  "Maximum number of native search results, between 1 and 500."
  :type '(integer :tag "Result limit")
  :group 'guixvis)

(defcustom guixvis-request-timeout 10
  "Seconds to wait for a response from the local web service."
  :type 'number
  :group 'guixvis)

(defvar guixvis-search-history nil
  "Minibuffer history for native package searches.")

(defvar guixvis--response-limit (* 8 1024 1024)
  "Largest response, in bytes including headers, read from the service.")

(defvar-local guixvis--query "")
(defvar-local guixvis--installed-only nil)
(defvar-local guixvis--package-name nil)
(defvar-local guixvis--package-id nil)
(defvar-local guixvis--snapshot nil)
(defvar-local guixvis--package-data nil)
(defvar-local guixvis--search-items nil)
(defvar-local guixvis--request-token nil)
(defvar-local guixvis--pending-request nil)

(cl-defstruct (guixvis--request-state
               (:constructor guixvis--make-request-state))
  buffer timer done success failure)

(define-error 'guixvis-stale-index "Package index changed; press s to search again")

(defun guixvis--reference-path (endpoint name id snapshot)
  "Return ENDPOINT's API path for NAME, optionally exact ID and SNAPSHOT.
Reject partial identities; zero is a valid package ID."
  (unless (member endpoint '("package" "graph"))
    (user-error "Invalid package reference endpoint"))
  (unless (guixvis--valid-package-name-p name)
    (user-error "Invalid Guix package name"))
  (let ((path (concat endpoint "/" (url-hexify-string name)))
        (case-fold-search nil))
    (cond
     ((and (null id) (null snapshot)) path)
     ((not (and (integerp id) (<= 0 id #xffffffff)
                (stringp snapshot)
                (string-match-p "\\`[0-9a-f]\\{64\\}\\'" snapshot)))
      (user-error "Invalid package reference; search again"))
     (t (format "%s?id=%d&snapshot=%s" path id snapshot)))))

(defun guixvis--package-path (name id snapshot)
  "Return the package API path for NAME, optionally exact ID and SNAPSHOT."
  (guixvis--reference-path "package" name id snapshot))

(defun guixvis--base-url ()
  "Return the validated service URL without a trailing slash."
  (unless (and (stringp guixvis-web-url)
               (let ((case-fold-search t))
                 (string-match-p
                  (concat "\\`https?://\\(?:127\\.0\\.0\\.1\\|localhost"
                          "\\|\\[::1\\]\\)\\(?::[0-9]+\\)?/?\\'")
                  guixvis-web-url)))
    (user-error "Set `guixvis-web-url' to a loopback HTTP(S) URL without credentials or a path"))
  (let* ((parsed (url-generic-parse-url guixvis-web-url))
         (port (url-port parsed)))
    (unless (and (integerp port) (<= 1 port 65535))
      (user-error "Invalid port in `guixvis-web-url'")))
  (string-remove-suffix "/" guixvis-web-url))

(defun guixvis--valid-package-name-p (name)
  "Return non-nil when NAME is a safe Guix package name."
  (and (stringp name)
       (<= (length name) 128)
       (let ((case-fold-search nil))
         (string-match-p "\\`[A-Za-z0-9][A-Za-z0-9+._-]*\\'" name))))

(defun guixvis--clean-text (text &optional single-line)
  "Remove terminal control characters from TEXT.
When SINGLE-LINE is non-nil, replace newlines and tabs with spaces."
  (unless (stringp text)
    (error "Invalid text in package response"))
  (replace-regexp-in-string
   (if single-line "[[:cntrl:]]" "[\0-\10\13-\37\177]") " " text))

(defun guixvis--connection-help (reason)
  "Describe REASON and how to connect to Guixvis."
  (format "%s. Start `guixvis web', check `guixvis-web-url', then press g"
          reason))

(defun guixvis--dispose-request (request)
  "Cancel REQUEST and release its timer and response buffer."
  (when request
    (setf (guixvis--request-state-done request) t)
    (when (timerp (guixvis--request-state-timer request))
      (cancel-timer (guixvis--request-state-timer request)))
    (let ((buffer (guixvis--request-state-buffer request)))
      (when (buffer-live-p buffer)
        (let ((process (get-buffer-process buffer)))
          (when (process-live-p process)
            (delete-process process)))
        (kill-buffer buffer)))))

(defun guixvis--cancel-pending-request ()
  "Release the request owned by the current Guixvis buffer."
  (let ((request guixvis--pending-request))
    ;; Invalidate callbacks before disposing resources that can run hooks.
    (setq guixvis--request-token nil guixvis--pending-request nil)
    (guixvis--dispose-request request)))

(defun guixvis--setup-native-buffer ()
  "Install request cleanup for the current native Guixvis buffer."
  (add-hook 'change-major-mode-hook #'guixvis--cancel-pending-request nil t)
  (add-hook 'kill-buffer-hook #'guixvis--cancel-pending-request nil t))

(defun guixvis--response-data (status)
  "Read the JSON response in the current URL buffer, checking STATUS."
  (cond
   ((eq url-http-response-status 409)
    (signal 'guixvis-stale-index nil))
   ((and (integerp url-http-response-status)
         (= url-http-response-status 503))
    (error "Local service temporarily unavailable (building or busy); wait a moment and press g"))
   ((and (integerp url-http-response-status)
         (= url-http-response-status 404))
    (error "Package not found; press s to search again"))
   ((and (integerp url-http-response-status)
         (<= 300 url-http-response-status 399))
    (error "The service redirected the request; configure its direct loopback URL"))
   ((plist-get status :error)
    (error "%s" (guixvis--connection-help "Cannot reach the local service")))
   ((not (eq url-http-response-status 200))
    (error "Local service returned HTTP %s" url-http-response-status)))
  (unless (bound-and-true-p url-http-end-of-headers)
    (error "Invalid response from the local service"))
  (when-let* ((problem (guixvis--response-problem)))
    (error "%s" problem))
  (goto-char url-http-end-of-headers)
  (condition-case nil
      (json-parse-buffer :object-type 'alist :array-type 'list
                         :null-object nil :false-object nil)
    (error (error "The local service returned invalid JSON"))))

(defun guixvis--response-problem ()
  "Return why the partial response in this buffer must be refused, or nil."
  (cond
   ((> (buffer-size) guixvis--response-limit)
    (format "Response from the local service is too large (over %s); narrow the request"
            (file-size-human-readable guixvis--response-limit)))
   ;; Emacs would inflate the body after this limit had been checked.
   ((save-excursion
      (goto-char (point-min))
      (let ((case-fold-search t)
            (end (save-excursion (re-search-forward "\r?\n\r?\n" nil t))))
        (re-search-forward "^content-encoding:[ \t]*[^ \t\r\n]" end t)))
    "The local service sent a compressed response that was not requested")))

(defun guixvis--bound-response (request)
  "Stop REQUEST as soon as its unfinished response must be refused.
The check belongs to the response buffer, because `url-http' can replace the
connection of a request that is still running."
  (add-hook
   'after-change-functions
   (lambda (&rest _)
     (unless (guixvis--request-state-done request)
       (when-let* ((problem (guixvis--response-problem)))
         (setf (guixvis--request-state-done request) t)
         (when-let* ((process (get-buffer-process (current-buffer))))
           (set-process-sentinel process #'ignore)
           (delete-process process))
         ;; `url-http' is still working in this buffer; release it afterwards.
         (run-at-time 0 nil
                      (lambda ()
                        (guixvis--dispose-request request)
                        (funcall (guixvis--request-state-failure request) problem))))))
   nil t))

(defun guixvis--request (path success failure)
  "Fetch API PATH asynchronously and call SUCCESS or FAILURE.
SUCCESS receives parsed JSON; FAILURE receives a readable error string.
Requests bypass proxies, omit cookies, and do not follow redirects."
  (let ((address (concat (guixvis--base-url) "/api/v1/" path))
        (request (guixvis--make-request-state :success success :failure failure))
        (url-proxy-services '(("no_proxy" . ".*")))
        (url-request-extra-headers '(("Accept" . "application/json")))
        (url-request-method "GET")
        (url-request-data nil)
        (url-mime-encoding-string "identity")
        (url-max-redirections 0))
    (unless (and (numberp guixvis-request-timeout)
                 (> guixvis-request-timeout 0))
      (user-error "Set `guixvis-request-timeout' to a positive number"))
    (condition-case nil
        (let ((buffer
               (url-retrieve
                address
                (lambda (status)
                  (unless (guixvis--request-state-done request)
                    (setf (guixvis--request-state-done request) t)
                    (when (timerp (guixvis--request-state-timer request))
                      (cancel-timer (guixvis--request-state-timer request)))
                    (unwind-protect
                        (condition-case response-error
                            (funcall success (guixvis--response-data status))
                          (error (funcall failure
                                          (propertize (error-message-string response-error)
                                                      'guixvis-stale
                                                      (eq (car response-error) 'guixvis-stale-index)))))
                      (kill-buffer (current-buffer)))))
                nil t t)))
          (unless (or buffer (guixvis--request-state-done request))
            (error "Cannot create a connection to the local service"))
          (setf (guixvis--request-state-buffer request) buffer)
          (unless (guixvis--request-state-done request)
            (with-current-buffer buffer
              ;; URL parsing happens later, outside the dynamic bindings above.
              (setq-local url-max-redirections 0)
              (guixvis--bound-response request))
            (setf (guixvis--request-state-timer request)
                  (run-at-time
                   guixvis-request-timeout nil
                   (lambda ()
                     (unless (guixvis--request-state-done request)
                       (guixvis--dispose-request request)
                       (funcall failure
                                (guixvis--connection-help "The request timed out"))))))))
      (error
       (unless (guixvis--request-state-done request)
         (guixvis--dispose-request request)
         (funcall failure (guixvis--connection-help "Cannot create a connection to the local service")))))
    request))

(defun guixvis--show-error (text)
  "Show TEXT in the current native buffer and the echo area."
  (setq text (guixvis--clean-text text t)
        guixvis--search-items nil guixvis--package-data nil)
  (when (derived-mode-p 'guixvis-search-mode)
    (setq tabulated-list-entries nil)
    (tabulated-list-print))
  (when (derived-mode-p 'guixvis-package-mode)
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert text "\n")))
  (when (get-text-property 0 'guixvis-stale text)
    (setq guixvis--package-name nil guixvis--package-id nil guixvis--snapshot nil))
  (setq header-line-format (propertize text 'face 'error)
        mode-line-process " [error]")
  (message "Guixvis: %s" text))

(defun guixvis--fetch (path render &optional failure)
  "Fetch PATH for this buffer and call RENDER only for its current request.
Optional FAILURE receives an error string in this buffer; it defaults to
`guixvis--show-error'.  RENDER errors are routed through FAILURE."
  (guixvis--cancel-pending-request)
  (let ((target (current-buffer))
        (token (make-symbol "guixvis-request"))
        (completed nil))
    (setq guixvis--request-token token
          header-line-format "Loading packages…"
          mode-line-process " [loading]")
    (let ((request
           (guixvis--request
           path
           (lambda (data)
             (when (buffer-live-p target)
               (with-current-buffer target
                 (when (eq token guixvis--request-token)
                   (setq completed t guixvis--pending-request nil)
                   (funcall render data)))))
           (lambda (error-text)
             (when (buffer-live-p target)
               (with-current-buffer target
                 (when (eq token guixvis--request-token)
                   (setq completed t guixvis--pending-request nil)
                   (funcall (or failure #'guixvis--show-error) error-text))))))))
      ;; A transport can complete synchronously, or a renderer can replace
      ;; this view before the transport returns its request state.
      (if (and (buffer-live-p target)
               (eq token (buffer-local-value 'guixvis--request-token target))
               (not completed))
          (with-current-buffer target (setq guixvis--pending-request request))
        (guixvis--dispose-request request)))))

(defun guixvis--terminal (program args)
  "Run PROGRAM with ARGS, reusing the live \"*guixvis*\" terminal."
  (let ((buffer (get-buffer-create "*guixvis*")))
    (unless (comint-check-proc buffer)
      (with-current-buffer buffer
        (term-mode))
      (term-exec buffer "guixvis" program nil args))
    (switch-to-buffer buffer)
    (with-current-buffer buffer
      (term-char-mode))
    buffer))

;;;###autoload
(defun guixvis (&optional args)
  "Run guixvis, the interactive Guix package explorer, in a terminal buffer.
With a prefix argument, prompt for additional command line arguments
\(see `guixvis-arguments').  A running terminal is reused; quit its process
before launching with different arguments."
  (interactive
   (list (and current-prefix-arg
              (split-string-and-unquote (read-string "Arguments for guixvis: ")))))
  (unless (or (file-executable-p guixvis-program)
              (executable-find guixvis-program))
    (user-error "guixvis not found; install it or set `guixvis-program'"))
  (guixvis--terminal guixvis-program (append guixvis-arguments args)))

;;;###autoload
(defun guixvis-web ()
  "Open the guixvis web interface in a browser.
Start it first with \"guixvis web\"; see `guixvis-web-url'."
  (interactive)
  (browse-url (guixvis--base-url)))

(defvar guixvis-search-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map tabulated-list-mode-map)
    (define-key map (kbd "RET") #'guixvis-package-at-point)
    (define-key map (kbd "v") #'guixvis-graph-at-point)
    (define-key map (kbd "s") #'guixvis-search)
    (define-key map (kbd "/") #'guixvis-search)
    (define-key map (kbd "i") #'guixvis-toggle-installed)
    (define-key map (kbd "w") #'guixvis-copy-command)
    (define-key map (kbd "b") #'guixvis-web)
    map)
  "Keymap for native Guixvis search results.")

(define-derived-mode guixvis-search-mode tabulated-list-mode "Guixvis"
  "Browse Guix packages asynchronously through the local service.
RET shows details, v opens a graph, s searches, i shows installed packages
only, g refreshes, w copies a command."
  (setq tabulated-list-format
        [("Package" 26 t) ("Version" 16 t)
         ("Deps" 6 guixvis--sort-dependencies :right-align t)
         ("Used by" 8 guixvis--sort-dependents :right-align t)
         ("Variant" 22 t)
         ("Installed" 14 t)
         ("Synopsis" 0 t)])
  (setq tabulated-list-padding 2
        tabulated-list-sort-key nil)
  (setq-local revert-buffer-function #'guixvis--refresh-search)
  (guixvis--setup-native-buffer)
  (tabulated-list-init-header))

(defun guixvis--sort-dependencies (a b)
  "Compare the dependency counts of table entries A and B."
  (< (string-to-number (aref (cadr a) 2))
     (string-to-number (aref (cadr b) 2))))

(defun guixvis--sort-dependents (a b)
  "Compare the dependent counts of table entries A and B."
  (< (string-to-number (aref (cadr a) 3))
     (string-to-number (aref (cadr b) 3))))

(defun guixvis--installed (data)
  "Return DATA's validated installed state as (STATE . VERSIONS), or nil.
Services before Guixvis 0.11 do not report one."
  (when (assq 'installed data)
    (let* ((installed (alist-get 'installed data))
           (valid (and (proper-list-p installed) (cl-every #'consp installed)))
           (state (and valid (alist-get 'state installed)))
           (versions (and valid (alist-get 'versions installed))))
      (unless (and (member state '("installed" "other-version" "ambiguous"
                                   "not-installed" "unknown"))
                   (proper-list-p versions)
                   (cl-every (lambda (entry)
                               (and (proper-list-p entry) (cl-every #'consp entry)
                                    (stringp (alist-get 'version entry))
                                    (proper-list-p (alist-get 'outputs entry))
                                    (cl-every #'stringp (alist-get 'outputs entry))))
                             versions))
        (error "Invalid installed state from the local service"))
      (cons state versions))))

(defun guixvis--installed-column (item)
  "Return the installed column for search ITEM."
  (pcase (guixvis--installed item)
    ('nil "")
    (`("installed" . ,_) "yes")
    (`("ambiguous" . ,_) "yes, variant?")
    (`("other-version" . ,versions)
     (guixvis--clean-text
      (mapconcat (lambda (entry) (alist-get 'version entry)) versions ", ") t))
    (`("not-installed" . ,_) "no")
    (_ "unknown")))

(defun guixvis--installed-description (data)
  "Describe the installed state in package DATA, or return nil."
  (when-let* ((installed (guixvis--installed data)))
    (let ((versions (mapconcat
                     (lambda (entry)
                       (format "%s (%s)" (alist-get 'version entry)
                               (string-join (alist-get 'outputs entry) ", ")))
                     (cdr installed) " · ")))
      (guixvis--clean-text
       (pcase (car installed)
         ("installed" versions)
         ("other-version"
          (format "%s; the index has %s" versions (alist-get 'version data)))
         ("ambiguous"
          (concat versions "; several variants match, the exact one is unknown"))
         ("not-installed" "no")
         (_ (concat "unknown, " (guixvis--profile-problem data))))
       t))))

(defun guixvis--profile-problem (data)
  "Return the reason DATA gives for an unknown profile."
  (let ((message (alist-get 'message (alist-get 'profile data))))
    (if (stringp message) (guixvis--clean-text message t)
      "the profile could not be read")))

(defun guixvis--search-entry (item)
  "Validate a search ITEM and turn it into a table entry."
  (unless (and (proper-list-p item) (cl-every #'consp item))
    (error "Invalid package entry from the local service"))
  (let ((name (alist-get 'name item))
        (id (alist-get 'id item))
        (snapshot (alist-get 'snapshot item))
        (deps (alist-get 'deps item))
        (dependents (alist-get 'dependents item)))
    (unless (and (guixvis--valid-package-name-p name)
                 (natnump deps) (natnump dependents))
      (error "Invalid package entry from the local service"))
    (guixvis--package-path name id snapshot)
    (dolist (key '(catalog nameMatch))
      (when (and (assq key item) (not (memq (alist-get key item) '(nil t))))
        (error "Invalid package metadata from the local service")))
    (list (if id (cons snapshot id) name) (vector name
                       (guixvis--clean-text (alist-get 'version item) t)
                       (number-to-string deps)
                       (number-to-string dependents)
                       (if id
                           (format "ID %d · %s" id
                                   (if (assq 'catalog item)
                                       (if (alist-get 'catalog item) "catalog" "private")
                                     "unknown"))
                         "name only")
                       (guixvis--installed-column item)
                       (guixvis--clean-text (alist-get 'synopsis item) t)))))

(defun guixvis--render-search (data)
  "Display the search response DATA in the current buffer."
  (unless (and (proper-list-p data) (cl-every #'consp data)
               (assq 'items data) (proper-list-p (alist-get 'items data))
               (<= (length (alist-get 'items data)) 500))
    (error "Invalid search response from the local service"))
  (dolist (key '(complete capped))
    (when (and (assq key data) (not (memq (alist-get key data) '(nil t))))
      (error "Invalid search response metadata from the local service")))
  (dolist (key '(generation diagnostics_count))
    (when (and (assq key data) (not (natnump (alist-get key data))))
      (error "Invalid search response count from the local service")))
  (when (and guixvis--installed-only (not (alist-get 'installed_only data)))
    (error "The running service cannot filter installed packages; restart `guixvis web'"))
  (let ((entries (mapcar #'guixvis--search-entry (alist-get 'items data)))
        (selected (tabulated-list-get-id))
        (snapshot (alist-get 'snapshot data)))
    (when (assq 'snapshot data)
      (guixvis--package-path "snapshot" 0 snapshot))
    (dolist (item (alist-get 'items data))
      (when (alist-get 'snapshot item)
        (if snapshot
            (unless (equal snapshot (alist-get 'snapshot item))
              (error "Unexpected search snapshot; press s to search again"))
          (setq snapshot (alist-get 'snapshot item)))))
    (setq tabulated-list-entries entries
          guixvis--search-items (cl-mapcar #'cons (mapcar #'car entries)
                                         (alist-get 'items data)))
    (tabulated-list-print t)
    (when selected
      (goto-char (point-min))
      (while (and (not (eobp)) (not (equal selected (tabulated-list-get-id))))
        (forward-line 1))
      (when (eobp) (goto-char (point-min))))
    (tabulated-list-init-header)
    (setq mode-line-process
          (format " [%d%s packages%s%s%s%s]" (length entries)
                  (if (alist-get 'capped data) "+" "")
                  (if (alist-get 'capped data) "; narrow the query" "")
                  (cond ((not guixvis--installed-only) "")
                        ((alist-get 'known (alist-get 'profile data))
                         "; installed only, i shows all")
                        (t (concat "; Installed packages unknown: "
                                   (guixvis--profile-problem data))))
                  (if (and (null entries)
                           (or (not guixvis--installed-only)
                               (alist-get 'known (alist-get 'profile data))))
                      "; No matches; press s to search again" "")
                  (if (and (assq 'complete data) (not (alist-get 'complete data)))
                      (format "; Incomplete index: %s extraction diagnostics"
                              (if (assq 'diagnostics_count data)
                                  (alist-get 'diagnostics_count data) "unknown"))
                    "")))
    (message "Guixvis: %d%s packages for %S; RET details, v graph, s search, g refresh, w copy command"
             (length entries) (if (alist-get 'capped data) "+" "") guixvis--query)))

(defun guixvis--refresh-search (&rest _ignored)
  "Refresh results for the current native search."
  (unless (and (integerp guixvis-search-limit)
               (<= 1 guixvis-search-limit 500))
    (user-error "Set `guixvis-search-limit' between 1 and 500"))
  (guixvis--fetch
   (format "search?q=%s&limit=%d%s" (url-hexify-string guixvis--query)
           guixvis-search-limit (if guixvis--installed-only "&installed=1" ""))
   #'guixvis--render-search))

(defun guixvis-toggle-installed ()
  "Switch the package list between installed packages and all packages.
Only the default Guix profile is considered."
  (interactive)
  (unless (derived-mode-p 'guixvis-search-mode)
    (user-error "Run `guixvis-search' first"))
  (setq guixvis--installed-only (not guixvis--installed-only))
  (guixvis--refresh-search))

;;;###autoload
(defun guixvis-search (query)
  "Search for QUERY using the local Guixvis service without blocking Emacs.
Start \"guixvis web\" first.  An empty query lists packages up to
`guixvis-search-limit'.  Searches are limited to 200 characters."
  (interactive (list (read-string "Guix packages: " guixvis--query
                                 'guixvis-search-history)))
  (unless (and (stringp query) (<= (length query) 200))
    (user-error "Search queries must be strings of at most 200 characters"))
  (guixvis--base-url)
  (let ((buffer (get-buffer-create "*Guixvis packages*")))
    (pop-to-buffer buffer)
    (unless (derived-mode-p 'guixvis-search-mode)
      (guixvis-search-mode))
    (setq guixvis--query query
          guixvis--search-items nil
          tabulated-list-entries nil)
    (tabulated-list-print)
    (guixvis--refresh-search)))

(defvar guixvis-package-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map (kbd "s") #'guixvis-search)
    (define-key map (kbd "g") #'guixvis--refresh-package)
    (define-key map (kbd "v") #'guixvis-graph-at-point)
    (define-key map (kbd "w") #'guixvis-copy-command)
    (define-key map (kbd "b") #'guixvis-web)
    (define-key map (kbd "TAB") #'forward-button)
    (define-key map (kbd "<backtab>") #'backward-button)
    map)
  "Keymap for native Guixvis package details.")

(define-derived-mode guixvis-package-mode special-mode "Guixvis Package"
  "Show a Guix package and follow its dependency links.
TAB moves between dependencies, RET follows a link, v opens a graph,
and w copies a command."
  (setq-local truncate-lines nil)
  (setq-local revert-buffer-function #'guixvis--refresh-package)
  (guixvis--setup-native-buffer))

(defun guixvis--insert-package-links (heading packages)
  "Insert HEADING and buttons for PACKAGES."
  (unless (listp packages)
    (error "Invalid dependency list from the local service"))
  (insert (propertize (format "\n%s (%d)\n" heading (length packages))
                      'face 'bold))
  (if (null packages)
      (insert "  None\n")
    (dolist (package packages)
      (let ((name (alist-get 'name package))
            (kinds (or (alist-get 'kinds package)
                       (and (alist-get 'kind package) (list (alist-get 'kind package))))))
        (unless (guixvis--valid-package-name-p name)
          (error "Invalid dependency name from the local service"))
        (insert "  ")
        (guixvis--package-path name (alist-get 'id package) (alist-get 'snapshot package))
        (insert-text-button
         name 'follow-link t 'guixvis-package name 'guixvis-ref package
         'action (lambda (button)
                   (guixvis--open-ref (button-get button 'guixvis-ref))))
        (when (alist-get 'id package)
          (insert (format "  %s · ID %d" (guixvis--clean-text (or (alist-get 'version package) "") t)
                          (alist-get 'id package))))
        (when kinds
          (insert "  (" (mapconcat (lambda (kind) (guixvis--clean-text kind t)) kinds ", ") ")"))
        (insert "\n")))))

(defun guixvis--render-package (data)
  "Display package response DATA in the current buffer."
  (unless (and (listp data)
               (equal (alist-get 'name data) guixvis--package-name)
               (or (null guixvis--package-id)
                   (and (equal (alist-get 'id data) guixvis--package-id)
                        (equal (alist-get 'snapshot data) guixvis--snapshot))))
    (error "Unexpected package identity; press s to search again"))
  (guixvis--package-path guixvis--package-name (alist-get 'id data) (alist-get 'snapshot data))
  (setq guixvis--package-id (alist-get 'id data)
        guixvis--snapshot (alist-get 'snapshot data)
        guixvis--package-data data)
  (let ((inhibit-read-only t))
    (erase-buffer)
    (insert (propertize guixvis--package-name 'face 'bold) "  "
            (guixvis--clean-text (alist-get 'version data) t) "\n\n"
            (guixvis--clean-text (alist-get 'synopsis data)) "\n\n"
            (guixvis--clean-text (or (alist-get 'description data) "")) "\n\n")
    (insert "License: "
            (mapconcat (lambda (license) (guixvis--clean-text license t))
                       (alist-get 'licenses data) ", ") "\n"
            "Homepage: " (guixvis--clean-text (or (alist-get 'homepage data) "") t)
            "\nSource: " (guixvis--clean-text (or (alist-get 'file data) "") t))
    (when (natnump (alist-get 'line data))
      (insert (format ":%d" (alist-get 'line data))))
    (insert "\n")
    (when-let* ((origin (alist-get 'origin data)))
      (insert (format "Guix origin %s · %s\nGuix: %s\n"
                      (if (alist-get 'verified origin) "verified" "unverified")
                      (guixvis--clean-text (or (alist-get 'system origin) "unknown system") t)
                      (guixvis--clean-text (or (alist-get 'executable origin) "unknown executable") t)))
      (dolist (channel (alist-get 'channels origin))
        (insert (guixvis--clean-text (alist-get 'name channel) t) "@"
                (guixvis--clean-text (alist-get 'commit channel) t) "\n")))
    (when guixvis--package-id
      (insert (format "ID: %d · %s\n" guixvis--package-id
                      (if (alist-get 'catalog data) "catalog" "private dependency"))))
    (when-let* ((installed (guixvis--installed-description data)))
      (insert "Installed: " installed "\n"))
    (when (and (assq 'command_safe data) (not (alist-get 'command_safe data)))
      (insert "Private or ambiguous variant: a copied name/version command may select a different package.\n"))
    (when (and (assq 'complete data) (not (alist-get 'complete data)))
      (insert (format "Incomplete index: %s extraction diagnostics.\n" (alist-get 'diagnostics_count data))))
    (guixvis--insert-package-links "Dependencies" (alist-get 'deps data))
    (guixvis--insert-package-links "Dependents" (alist-get 'dependents data))
    (guixvis--insert-package-links "Same module" (alist-get 'module_neighbors data))
    (goto-char (point-min)))
  (setq header-line-format
        "TAB / RET follow package links  ·  v graph  w copy command  s search  g refresh  q quit"
        mode-line-process nil))

(defun guixvis--refresh-package (&rest _ignored)
  "Refresh the package shown in the current details buffer."
  (unless (guixvis--valid-package-name-p guixvis--package-name)
    (user-error "No package selected"))
  (guixvis--fetch (guixvis--package-path guixvis--package-name guixvis--package-id guixvis--snapshot)
                 #'guixvis--render-package))

;;;###autoload
(defun guixvis-package (name)
  "Show details for the Guix package NAME asynchronously."
  (interactive (list (read-string "Guix package: " (guixvis--name-at-point))))
  (guixvis--open-package name nil nil))

(defun guixvis--open-ref (ref)
  "Open REF without losing its snapshot or object ID."
  (if (or (alist-get 'id ref) (alist-get 'snapshot ref))
      (guixvis--open-package (alist-get 'name ref) (alist-get 'id ref) (alist-get 'snapshot ref))
    (guixvis-package (alist-get 'name ref))))

(defun guixvis--open-package (name id snapshot)
  "Open NAME with optional exact ID and SNAPSHOT in the details buffer."
  (guixvis--package-path name id snapshot)
  (guixvis--base-url)
  (let ((buffer (get-buffer-create "*Guixvis package*")))
    (pop-to-buffer buffer)
    (unless (derived-mode-p 'guixvis-package-mode)
      (guixvis-package-mode))
    (setq guixvis--package-name name guixvis--package-id id guixvis--snapshot snapshot
          guixvis--package-data nil)
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert "Loading " name "…\n"))
    (guixvis--refresh-package)))

(defun guixvis--name-at-point ()
  "Return the package selected at point, or nil."
  (alist-get 'name (guixvis--ref-at-point)))

(defun guixvis--ref-at-point ()
  "Return the complete package reference selected at point, or nil."
  (or (and (derived-mode-p 'guixvis-search-mode)
           (cdr (assoc (tabulated-list-get-id) guixvis--search-items)))
      (let ((button (button-at (point))))
        (and button (button-get button 'guixvis-ref)))
      guixvis--package-data
      (and guixvis--package-name
           `((name . ,guixvis--package-name) (id . ,guixvis--package-id)
             (snapshot . ,guixvis--snapshot)))))

(defun guixvis-package-at-point ()
  "Open details for the package at point."
  (interactive)
  (let ((ref (guixvis--ref-at-point)))
    (unless ref (user-error "Move to a package row first"))
    (guixvis--open-ref ref)))

(defun guixvis--command (action name &optional version)
  "Return a safely quoted Guix ACTION for package NAME and optional VERSION."
  (unless (member action '("install" "remove" "show" "shell"))
    (user-error "Choose install, remove, show, or shell"))
  (unless (guixvis--valid-package-name-p name)
    (user-error "Invalid Guix package name"))
  ;; Names cannot contain quotes or begin with an option.  Single quotes
  ;; prevent shell expansion; `guix shell' reserves -- for its command.
  (when (and version (not (and (stringp version)
                               (string-match-p "\\`[A-Za-z0-9+._:~-]+\\'" version))))
    (user-error "Invalid Guix package version"))
  (format "guix %s %s'%s'" action (if (equal action "shell") "" "-- ")
          (if version (concat name "@" version) name)))

;;;###autoload
(defun guixvis-copy-command (action)
  "Copy a Guix ACTION for the selected package to the kill ring.
Choose install, remove, show, or shell.  This never executes the command."
  (interactive (list (completing-read "Copy Guix command: "
                                     '("install" "remove" "show" "shell")
                                     nil t nil nil "install")))
  (let* ((ref (guixvis--ref-at-point))
         (name (alist-get 'name ref)))
    (unless name (user-error "No package selected"))
    (let ((command (guixvis--command action name (alist-get 'version ref))))
      (kill-new command)
      (message "%s: %s"
               (if (and (alist-get 'id ref) (not (alist-get 'command_safe ref)))
                   "Copied name/version only, not guaranteed to select this variant; review before running"
                 "Copied; review before running") command))))

(defvar guixvis-popup-installed nil
  "Non-nil once the guixvis entries were added to the `guix' popup.")

;;;###autoload
(defun guixvis-popup-install ()
  "Add the guixvis commands to the Emacs-Guix `guix' popup.
They land in the \"Miscellaneous commands\" group, bound to \"v\" (the
terminal UI) and \"V\" (the web interface).  Requires Emacs-Guix; does
nothing useful without it."
  (interactive)
  (require 'transient nil t)
  (require 'guix-popup nil t)
  (cond
   ((not (fboundp 'transient-insert-suffix))
    (user-error "`guixvis-popup-install' needs Emacs-Guix and `transient'"))
   ((not (fboundp 'guix-popup))
    (user-error "The `guix' popup is not available; is Emacs-Guix installed?"))
   (guixvis-popup-installed
    (message "guixvis is already in the guix popup"))
   (t
    ;; One call per entry: handing `transient-append-suffix' the whole list
    ;; makes it parse the lot as a single suffix.
    (if (fboundp 'transient-append-suffix)
        (progn
          (transient-append-suffix 'guix-popup "E" '("v" "guixvis" guixvis))
          (transient-append-suffix 'guix-popup "v" '("V" "guixvis web" guixvis-web)))
      ;; Older `transient' releases have no append variant.
      (transient-insert-suffix 'guix-popup "H" '("V" "guixvis web" guixvis-web))
      (transient-insert-suffix 'guix-popup "H" '("v" "guixvis" guixvis)))
    (setq guixvis-popup-installed t)
    (message "guixvis added to the guix popup (v / V)"))))

(provide 'guixvis)

;;; guixvis.el ends here
