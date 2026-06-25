import os
import sys
import math
from PIL import Image, ImageDraw, ImageFont

# Define your mapping array/dictionary here
# The script will validate that every discovered folder exists as a key in this mapping.
NAME_TO_FORMULA = {
    "v_active_aperf": "(1 + ACTIVE%) * APERF",
    "v_active_aperf_aperf_div_mperf": "(1 + ACTIVE%) * APERF * APERF /  MPERF",
    "v_active_ipc_aperf_aperf_div_mperf": "(1 + ACTIVE% * IPC) * APERF * APERF /  MPERF",
    "v_aperf": "APERF",
    "v_aperf_aperf_div_mperf": "APERF * APERF / MPERF",
    "v_enhanced_ipc_aperf_aperf_div_mperf": "(1 + IPC) * APERF * APERF / MPERF",
    "v_aperf_div_mperf": "APERF / MPERF"
}

def create_labeled_metric_grid():
    # 1. Parse command-line argument
    if len(sys.argv) < 2:
        print("Error: Missing filename argument.")
        print("Usage: python script.py <filename.png>")
        print("Example: python script.py latency.png")
        return

    target_file = sys.argv[1].strip()

    # 2. Discover and sort target directories
    folders = [f for f in os.listdir('.') if os.path.isdir(f) and 'v_' in f.lower()]
    folders.sort()  # Natural alphanumeric sort
    
    total_folders = len(folders)
    if total_folders == 0:
        print("Error: No matching version/experiment folders found in the current directory.")
        return

    print(f"Found {total_folders} experiment folders. Validating mappings...")

    # 3. Validation Flag against NAME_TO_FORMULA
    missing_mappings = [f for f in folders if f not in NAME_TO_FORMULA]
    if missing_mappings:
        print("\n[!] CONFIGURATION ERROR: Folder structure mismatch.")
        print(f"The following folders do not have corresponding entries in 'NAME_TO_FORMULA':")
        for missing in missing_mappings:
            print(f"  - {missing}")
        print("\nPlease update NAME_TO_FORMULA in the script before running again.")
        return

    # Verify target image files exist within folders
    for folder in folders:
        path = os.path.join(folder, target_file)
        if not os.path.exists(path):
            print(f"Error: Target file missing at '{path}'")
            return

    # 4. Calculate Dynamic Grid (Xr by 3c configuration)
    cols = 3
    rows = math.ceil(total_folders / cols)
    print(f"Arranging grid: {rows} Row(s) x {cols} Column(s) for {total_folders} items.")

    # 5. Extract Dimensions from first sample image
    sample_path = os.path.join(folders[0], target_file)
    with Image.open(sample_path) as first_img:
        w, h = first_img.size
    
    # Configure responsive structural padding for typography scaling
    label_padding_y = int(h * 0.12)  
    slot_w = w
    slot_h = h + label_padding_y

    # Instantiate the dynamic master canvas layout
    grid_img = Image.new('RGB', (cols * slot_w, rows * slot_h), color='white')

    # 6. Render Grid Canvas Matrix
    for idx, folder_name in enumerate(folders):
        path = os.path.join(folder_name, target_file)
        
        # Grid placement spatial coordinates
        col_idx = idx % cols
        row_idx = idx // cols
        
        x_offset = col_idx * slot_w
        y_offset = row_idx * slot_h
        
        # Build independent element block cell
        cell = Image.new('RGB', (slot_w, slot_h), color='white')
        draw = ImageDraw.Draw(cell)
        
        # Load reliable Linux true-type vector fonts natively
        font = None
        font_size = int(w * 0.025)
        linux_fonts = [
            "DejaVuSans-Bold.ttf", 
            "DejaVuSans.ttf", 
            "LiberationSans-Bold.ttf",
            "LiberationSans-Regular.ttf", 
            "FreeSans.ttf"
        ]
        
        for font_name in linux_fonts:
            try:
                font = ImageFont.truetype(font_name, size=font_size)
                break
            except OSError:
                continue
                
        if font is None:
            font = ImageFont.load_default()

        # Display label: incorporates the formula mapping for clearer tracking context
        display_label = f"{NAME_TO_FORMULA[folder_name]}"

        # Center text elements perfectly on canvas block headers
        text_bbox = draw.textbbox((0, 0), display_label, font=font)
        text_w = text_bbox[2] - text_bbox[0]
        text_h = text_bbox[3] - text_bbox[1]
        
        text_x = (slot_w - text_w) // 2
        text_y = (label_padding_y - text_h) // 2
        
        draw.text((text_x, text_y), display_label, fill='black', font=font)
        
        # Merge sub-plot details directly onto the cell container layer
        with Image.open(path) as img:
            cell.paste(img, (0, label_padding_y))
        
        # Stamp local cell block back into top-level master image matrix
        grid_img.paste(cell, (x_offset, y_offset))
        print(f" -> Placed [{folder_name}] into Grid Row {row_idx}, Column {col_idx}")

    # 7. Output Result File
    output_name = f"dynamic_comparison_{os.path.splitext(target_file)[0]}.png"
    grid_img.save(output_name)
    print(f"\nSuccess! Stitched configuration matrix saved as: {output_name}")

if __name__ == "__main__":
    create_labeled_metric_grid()
