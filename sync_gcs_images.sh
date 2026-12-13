#!/bin/bash
 # ==============================================================================
  # Script: sync_gcs_images.sh
  # Description: Mirror GCS bucket to a local volume (Delete unmatched local files).
  # Usage: ./sync_gcs_images.sh
  # ==============================================================================

  # --- Configuration ---
  SOURCE="gs://andrejevici.appspot.com"
  MOUNT_POINT="/Volumes/1TB"
  DESTINATION="$MOUNT_POINT/images"
  LOG_FILE="$HOME/gcs_sync.log"

  # --- Mount Check ---
  echo "Checking if $MOUNT_POINT is mounted..."
  if ! mount | grep -q "on $MOUNT_POINT"; then
      echo "ERROR: Volume $MOUNT_POINT is not mounted."
      echo "Please plug in the drive and ensure it is mounted."
      exit 1
  fi
  echo "Volume verified: $MOUNT_POINT is mounted."

  echo "Starting MIRROR sync from $SOURCE to $DESTINATION..."
  echo "Note: Files in destination that do not exist in source WILL BE DELETED."

  # Ensure destination subdirectory exists
  if ! mkdir -p "$DESTINATION" 2>/dev/null; then
      echo "ERROR: Permission denied. Cannot create directory at $DESTINATION."
      echo "You may need to run 'sudo chown -R \$USER $MOUNT_POINT' once."
      exit 1
  fi

  # Execute the sync
  # --recursive: Sync directories recursively
  # --delete-unmatched-destination-objects: Delete local files not present in the bucket
  # tee -a: sends output to BOTH the terminal and the log file
  gcloud storage rsync --recursive --delete-unmatched-destination-objects "$SOURCE" "$DESTINATION" 2>&1 | tee -a "$LOG_FILE"

  if [ ${PIPESTATUS[0]} -eq 0 ]; then
      echo "--------------------------------------------------"
      echo "Sync completed successfully."
  else
      echo "--------------------------------------------------"
      echo "Sync failed. Check $LOG_FILE for details."
      exit 1
  fi
