/**
 * Functions for Generic API calls.
 */
import * as LRR from "lrr-common";
import I18N from "i18n";
import { createProgressWriteQueue } from "lrr-reader-progress";

let isScriptRunning = false;

// Inflight request cache: deduplicates concurrent GETs to the same URL.
// Only applied to GET; side-effectful verbs must not be merged.
const inflight = new Map();

const progressWriteQueue = createProgressWriteQueue({
    send: ({ endpoint, keepalive }) => fetch(endpoint, { method: "PUT", keepalive })
        .then(async (response) => {
            let data = {};
            try {
                data = await response.json();
            } catch {
                // Empty error responses are handled from the HTTP status.
            }
            return { code: response.status, data };
        }),
});

async function readAPIResponse(response, { allowFailurePayload = false } = {}) {
    if (response.status === 204) return {};
    let data;
    try {
        data = await response.json();
    } catch (error) {
        if (!response.ok) throw new Error(`HTTP ${response.status}`, { cause: error });
        throw error;
    }
    const failedPayload = !allowFailurePayload && data && Object.hasOwn(data, "success") && !data.success;
    if (!response.ok || data?.errors || failedPayload) {
        throw new Error(data?.errors?.[0]?.message || data?.error || data?.message || `HTTP ${response.status}`);
    }
    return data;
}

/**
 * Call that shows a popup to the user on success/failure.
 * Returns the promise so you can add final callbacks if needed.
 * @param {*} endpoint URL endpoint
 * @param {*} method GET/PUT/DELETE/POST
 * @param {*} successMessage Message written in the toast if request succeeded (success = 1)
 * @param {*} errorMessage Header of the error message if request fails (success = 0)
 * @param {*} successCallback called if request succeeded
 * @returns The result of the callback, or NULL.
 */
export function callAPI(endpoint, method, successMessage, errorMessage, successCallback) {
    const endpointUrl = new LRR.ApiURL(endpoint);
    const verb = method || "GET";
    const dedupKey = verb === "GET" ? `GET ${endpointUrl}` : null;

    let dataPromise;
    if (dedupKey && inflight.has(dedupKey)) {
        dataPromise = inflight.get(dedupKey);
    } else {
        dataPromise = fetch(endpointUrl, { method: verb }).then(readAPIResponse);
        if (dedupKey) {
            inflight.set(dedupKey, dataPromise);
            // then(onFulfilled, onRejected) rather than finally() so cleanup doesn't
            // create an unhandled rejection when fetch errors out.
            const cleanup = () => {
                if (inflight.get(dedupKey) === dataPromise) inflight.delete(dedupKey);
            };
            dataPromise.then(cleanup, cleanup);
        }
    }

    return dataPromise
        .then((data) => {

            // Handle OpenAPI-style error messages (HTTP status code + message)
            if (Object.hasOwn(data, "errors")) {
                throw new Error(data.errors[0].message);
            }
            else // Handle LRR API-style error messages (success=0 + error string)
                if (Object.hasOwn(data, "success") && !data.success) {
                    throw new Error(data.error);
                } else {
                    let message = successMessage;
                    if ("successMessage" in data && data.successMessage) {
                        message = data.successMessage;
                    }
                    if (message !== null) {
                        LRR.toast({
                            heading: message,
                            icon: "success",
                            hideAfter: 7000,
                        });
                    }

                    if (typeof successCallback === "function") return successCallback(data);

                    return null;
                }
        })
        .catch((error) => LRR.showErrorToast(errorMessage, error));
}

/**
 * Silent version of callAPI that doesn't show any toasts, popups, or catches errors.
 * Returns the promise so you can chain/try-catch yourself.
 * @param {*} endpoint
 * @param {*} method
 * @returns The data from the API call. If any error occurs, this will throw.
 */
export function callAPISilent(endpoint, method, options = {}) {
    let endpointUrl = new LRR.ApiURL(endpoint);
    return fetch(endpointUrl, { ...options, method })
        .then(readAPIResponse)
        .then((data) => {
            // Handle OpenAPI-style error messages (HTTP status code + message)
            if (Object.hasOwn(data, "errors")) {
                throw new Error(data.errors[0].message);
            }
            else // Handle LRR API-style error messages (success=0 + error string)
                if (Object.hasOwn(data, "success") && !data.success) {
                    throw new Error(data.error);
                } else {
                    return data;
                }
        });
}

/**
 *
 * @param {*} endpoint URL endpoint
 * @param {*} method GET/PUT/DELETE/POST
 * @param {*} body Request body
 * @param {*} successMessage Message written in the toast if request succeeded (success = 1)
 * @param {*} errorMessage Header of the error message if request fails (success = 0)
 * @param {*} successCallback called if request succeeded
 * @param {*} contentType content type
 * @returns The result of the callback, or NULL.
 */
export function callAPIBody(endpoint, method, body, successMessage, errorMessage, successCallback, contentType = null) {
    let endpointUrl = new LRR.ApiURL(endpoint);
    const headers = contentType ? { "Content-Type": contentType } : undefined;
    return fetch(endpointUrl, { method, body, headers })
        .then(readAPIResponse)
        .then((data) => {
            if (Object.prototype.hasOwnProperty.call(data, "success") && !data.success) {
                throw new Error(data.error);
            } else {
                let message = successMessage;
                if ("successMessage" in data && data.successMessage) {
                    message = data.successMessage;
                }
                if (message !== null) {
                    LRR.toast({
                        heading: message,
                        icon: "success",
                        hideAfter: 7000,
                    });
                }

                if (typeof successCallback === "function") return successCallback(data);

                return null;
            }
        })
        .catch((error) => LRR.showErrorToast(errorMessage, error));
}

/**
 * Check the status of a Minion job until it's completed.
 * @param {*} jobId Job ID to check
 * @param {*} useDetail Whether to get full details or the job or not.
 *            This requires the user to be logged in.
 * @param {*} callback Execute a callback on successful job completion.
 * @param {*} failureCallback Execute a callback on unsuccessful job completion.
 * @param {*} progressCallback Execute a callback if the job reports progress. (aka, if there's anything in notes)
 */
export function checkJobStatus(jobId, useDetail, callback, failureCallback, progressCallback = null) {
    let endpoint = new LRR.ApiURL(useDetail ? `/api/minion/${jobId}/detail` : `/api/minion/${jobId}`);
    fetch(endpoint, { method: "GET" })
        .then(readAPIResponse)
        .then((data) => {
            if (data.error) throw new Error(data.error);

            if (data.state === "failed") {
                throw new Error(data.result?.error || data.result || "Job failed.");
            }

            if (data.state === "inactive") {
                // Job isn't even running yet, wait longer
                setTimeout(() => {
                    checkJobStatus(jobId, useDetail, callback, failureCallback, progressCallback);
                }, 5000);
                return;
            }

            if (data.state === "active") {

                if (progressCallback !== null) {
                    progressCallback(data.notes);
                }

                // Job is in progress, check again in a bit
                setTimeout(() => {
                    checkJobStatus(jobId, useDetail, callback, failureCallback, progressCallback);
                }, 1000);
                return;
            }

            if (data.state === "finished") {
                // Update UI with info
                callback(data);
                return;
            }
            throw new Error(`Unexpected Minion job state: ${data.state}`);
        })
        .catch((error) => { LRR.showErrorToast(I18N.MinionCheckError, error); failureCallback(error); });
}

/**
 * POSTs the data of the specified form to the page.
 * This is used for Edit, Config and Plugins.
 * @param {*} formSelector The form to POST
 * @returns the promise object so you can chain more callbacks.
 */
export function saveFormData(formSelector) {
    const postData = new FormData($(formSelector)[0]);

    return fetch(window.location.href, { method: "POST", body: postData })
        .then(readAPIResponse)
        .then((data) => {
            if (data.success) {
                LRR.toast({
                    heading: I18N.SaveSuccess,
                    icon: "success",
                });
                return data;
            } else {
                throw new Error(data.message);
            }
        })
        .catch((error) => {
            LRR.showErrorToast(I18N.SaveError, error);
            return null;
        });
}

export function triggerScript(namespace) {
    const scriptArg = $(`#${namespace}_ARG`).val() ?? "";
    const params = new URLSearchParams({ plugin: namespace, arg: scriptArg });

    if (isScriptRunning) {
        LRR.showErrorToast(I18N.ScriptRunning, I18N.ScriptRunningDesc);
        return;
    }

    isScriptRunning = true;
    $(".script-running").show();
    $(".stdbtn").hide();

    // Save data before triggering script
    let jobQueued = false;
    return saveFormData("#editPluginForm")
        .then((saved) => saved && callAPI(`/api/plugins/queue?${params}`, "POST", null, I18N.ScriptError,
            (data) => {
                jobQueued = true;
                // Check minion job state periodically while we're on this page
                checkJobStatus(
                    data.job,
                    true,
                    (d) => {
                        isScriptRunning = false;
                        $(".script-running").hide();
                        $(".stdbtn").show();

                        if (d.result.success === 1) {
                            LRR.toast({
                                heading: I18N.ScriptResult,
                                text: `<pre>${LRR.encodeHTML(JSON.stringify(d.result.data, null, 4))}</pre>`,
                                icon: "info",
                                hideAfter: 10000,
                                closeOnClick: false,
                                draggable: false,
                            });
                        } else LRR.showErrorToast(I18N.ScriptResultFail(d.result.error));
                    },
                    () => {
                        isScriptRunning = false;
                        $(".script-running").hide();
                        $(".stdbtn").show();
                    },
                );
            },
        ))
        .finally(() => {
            if (!jobQueued) {
                isScriptRunning = false;
                $(".script-running").hide();
                $(".stdbtn").show();
            }
        });
}

export function cleanTemporaryFolder() {
    return callAPI("/api/tempfolder", "DELETE", I18N.ClearCache, I18N.ClearCacheError, null);
}

export function invalidateCache() {
    return callAPI("/api/search/cache", "DELETE", I18N.CleanedCacheFolder, I18N.ErrorDeletingCache, null);
}

export function clearAllNewFlags() {
    return callAPI("/api/database/isnew", "DELETE", I18N.CleanedNewStats, I18N.CleanedError, null);
}

export function dropDatabase() {
    LRR.showPopUp({
        title: I18N.ConfirmVeryDestructive,
        text: I18N.DropDatabaseMsg,
        icon: "warning",
        showCancelButton: true,
        focusConfirm: false,
        confirmButtonText: I18N.ConfirmYes,
        reverseButtons: true,
        confirmButtonColor: "#d33",
    }).then((result) => {
        if (result.isConfirmed) {
            callAPI("/api/database/drop", "POST", I18N.DropDatabaseConfirm, I18N.GenericReponseError,
                () => {
                    setTimeout(() => { document.location.href = "./"; }, 1500);
                },
            );
        }
    });
}

export function cleanDatabase() {
    return callAPI("/api/database/clean", "POST", null, I18N.CleanedError,
        (data) => {
            LRR.toast({
                heading: I18N.CleanDatabaseMsg(data.deleted),
                icon: "success",
                hideAfter: 7000,
            });

            if (data.unlinked > 0) {
                LRR.toast({
                    heading: I18N.DatabaseUnlinkedWarning(data.unlinked),
                    text: I18N.DatabaseUnlinkedDesc,
                    icon: "warning",
                    hideAfter: 16000,
                });
            }
        },
    );
}

/**
 * @param {boolean} force
 * @returns {Promise<any>}
 */
export function regenerateThumbnails(force) {
    const forceparam = force ? 1 : 0;
    return callAPI(`/api/regen_thumbs?force=${forceparam}`, "POST",
        I18N.RegenThumbnailStarted,
        I18N.GenericReponseError,
        (data) => {
            // Disable the buttons to avoid accidental double-clicks.
            $("#genthumb-button").prop("disabled", true);
            $("#forcethumb-button").prop("disabled", true);

            // Check minion job state periodically while we're on this page
            checkJobStatus(
                data.job,
                true,
                (d) => {
                    $("#genthumb-button").prop("disabled", false);
                    $("#forcethumb-button").prop("disabled", false);
                    LRR.toast({
                        heading: I18N.RegenThumbnailSuccess,
                        text: LRR.encodeHTML(`${d.result.errors}`),
                        icon: "success",
                        hideAfter: 15000,
                        closeOnClick: false,
                        draggable: false,
                    });
                },
                () => {
                    $("#genthumb-button").prop("disabled", false);
                    $("#forcethumb-button").prop("disabled", false);
                },
            );
        },
    );
}

// Adds an archive to a category. Basic implementation to use everywhere.
export function addArchiveToCategory(arcId, catId) {
    return callAPI(`/api/categories/${catId}/${arcId}`, "PUT", I18N.AddedToCategory(arcId, catId), I18N.CategoryEditError, null);
}

// Ditto, but for removing.
export function removeArchiveFromCategory(arcId, catId) {
    return callAPI(`/api/categories/${catId}/${arcId}`, "DELETE", I18N.RemovedFromCategory(arcId, catId), I18N.CategoryEditError, null);
}

/**
 * Sends a DELETE request for that archive ID,
 * deleting the Redis key and attempting to delete the archive file.
 * @param {string} arcId Archive ID
 * @param {*} callback Callback to execute once the archive is deleted (usually a redirection)
 * @param {object} options Delete options
 * @param {number} options.callbackDelayMs Delay before callback execution
 * @param {Function} options.failureCallback Called when deletion fails
 */
export function deleteArchive(arcId, callback = () => {}, { callbackDelayMs = 1500, failureCallback = () => {} } = {}) {
    let endpoint = new LRR.ApiURL(`/api/archives/${arcId}`);
    return fetch(endpoint, { method: "DELETE" })
        .then((response) => readAPIResponse(response, { allowFailurePayload: true }))
        .then((data) => {
            if (!data.success) {
                LRR.toast({
                    heading: I18N.MissingFileDeletion,
                    text: I18N.MissingFileDeletionError,
                    icon: "warning",
                    hideAfter: 20000,
                });
                $(".stdbtn").hide();
                $("#goback").show();
                failureCallback(data);
            } else {
                LRR.toast({
                    heading: I18N.ArchiveDeleted,
                    text: LRR.encodeHTML(data.filename),
                    icon: "success",
                    hideAfter: 7000,
                });
                setTimeout(callback, callbackDelayMs);
            }
        })
        .catch((error) => {
            LRR.showErrorToast(I18N.ArchiveDeletedError, error);
            failureCallback(error);
        });
}

/**
 * Deletes a Tankoubon by ID. The archives remain in the library.
 * @param {string} id Tankoubon ID
 * @param {Function} callback Called after successful deletion
 * @param {object} options Delete options
 * @param {number} options.callbackDelayMs Delay before callback execution
 * @param {Function} options.failureCallback Called when deletion fails
 */
export function deleteTankoubon(id, callback = () => {}, { callbackDelayMs = 1500, failureCallback = () => {} } = {}) {
    const endpoint = new LRR.ApiURL(`/api/tankoubons/${id}`);
    return fetch(endpoint, { method: "DELETE" })
        .then((response) => readAPIResponse(response, { allowFailurePayload: true }))
        .then((data) => {
            if (!data.success) throw new Error(data.error);

            let message = I18N.TankoubonDeleted;
            if ("successMessage" in data && data.successMessage) {
                message = data.successMessage;
            }
            LRR.toast({
                heading: message,
                icon: "success",
                hideAfter: 7000,
            });
            setTimeout(callback, callbackDelayMs);
        })
        .catch((error) => {
            LRR.showErrorToast(I18N.TankoubonDeleteError, error);
            failureCallback(error);
        });
}

/**
 * Sends a UPDATE request for the metadata of the archive ID
 * @param {string} arcId Archive ID
 */
export function updateTagsFromArchive(arcId, tags) {
    const formData = new FormData();
    formData.append("tags", tags);

    return callAPIBody(`/api/archives/${arcId}/metadata`, "PUT", formData, I18N.EditMetadataSaved, I18N.EditMetadataError, null);
}

/**
 * Sends a UPDATE request for the additional tags of the Tankoubon ID
 * @param {string} tankId Tankoubon ID
 * @param {string|string[]} tags Comma-separated tag list (or array of tags) to replace the Tankoubon's current tags with
 */
export function updateTagsFromTankoubon(tankId, tags) {
    const tagString = Array.isArray(tags) ? tags.join(",") : tags;

    return callAPIBody(`/api/tankoubons/${tankId}`, "PUT", JSON.stringify({ metadata: { tags: tagString } }),
        I18N.EditMetadataSaved, I18N.TankoubonEditError, null, "application/json");
}

/**
 * Updates local storage with the category ID corresponding to the bookmark icon.
 * @returns a promise containing the category ID if exists or an empty string.
 */
export function loadBookmarkCategoryId() {
    return callAPI("/api/categories/bookmark_link", "GET", null, I18N.GetBookmarkError, (data) => {
        localStorage.setItem("bookmarkCategoryId", data.category_id);
        return data.category_id;
    });
}

/**
 * Update server-side read progression.
 *
 * @param {*} id Archive ID
 * @param {number} currentPage Page the user navigated to
 * @param {object} options Fetch options for lifecycle flushes
 * @param {boolean} options.keepalive Whether the request should outlive page unload
 */
export function updateServerSideProgress(id, currentPage, { keepalive = false } = {}) {

    let endpointUrl = id.startsWith("TANK_") ?
        new LRR.ApiURL(`/api/tankoubons/${id}/progress/${currentPage}`) :
        new LRR.ApiURL(`/api/archives/${id}/progress/${currentPage}`);

    const endpoint = endpointUrl.toString();
    return progressWriteQueue.enqueue(id, currentPage, { endpoint, keepalive })
        .then((response) => {
            if (response?.skipped) {
                return null;
            }

            const { code, data = {} } = response || {};
            if (code === 423) {
                throw new Error(I18N.GenericReponseError);
            }
            if (code < 200 || code >= 300) {
                throw new Error(data.error || I18N.GenericReponseError);
            }
            if (Object.prototype.hasOwnProperty.call(data, "success") && !data.success) {
                throw new Error(data.error);
            }

            let message = null;
            if ("successMessage" in data && data.successMessage) {
                message = data.successMessage;
            }
            if (message !== null) {
                LRR.toast({
                    heading: message,
                    icon: "success",
                    hideAfter: 7000,
                });
            }

            return null;
        })
        .catch((error) => LRR.showErrorToast(I18N.ReaderErrorProgress, error));
}
