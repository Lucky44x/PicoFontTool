package PicoFontTool

import "core:bytes"
/**
    Version 0.1 /// Author: Nick Balischewski

    Computes a font binary from the given BDF which encodes a 0x0000 -> 0xFFFF lookup table at the beginning of the file
    Each entry in the table is 3 bytes long and represents the offset from the beginning of the file to the start of the data for the given character
    Each Character encodes 3 bytes of meta information: 
        1/2 byte width              : unsigned 4bit int
        1/2 byte height             : unsigned 4bit int
        1/2 byte offX               : signed 4bit int
        1/2 byte offY               : signed 4bit int
        1 byte underline offset     : signed 8bit int
        1 byte advance offset       : unsigned 8bit int
    Followed by their bitmap
**/

import "core:strings"
import "core:strconv"
import "core:fmt"
import "core:os"
import "core:flags"

CharacterFlags :: enum(u8) {
    BOLD,
    STRIKE,
    ITALIC
}

Character :: struct {
    codepoint: u16,
    width, height, dwidth: u8,
    offX, offY: i8,
    underline_offset: i8,
    bitmap: []u8,
    currentBitmapIndex: int,
    flags: bit_set[CharacterFlags]
}

ParserState :: enum(u8) {
    NONE,
    PROPERTIES,
    CHARACTER,
    BITMAP
}

characterSet : map[u16]^Character
currentCharacter: ^Character
currentState: ParserState = .NONE
defaultChar: u16 = 0x0000
underlinePosition: i8 = 0

styleCutoff: uint = 255

Options :: struct {
    input_file: ^os.File `args:"pos=0,required,file=r" usage:"Input file"`,
    output_file: ^os.File `args:"pos=1,required,file=cw" usage:"Output file"`,
    style_cutoff: uint `args:"default=255" usage:"after this codepoint, characters will not be applicable for BOLD and ITALIC"`
}

main :: proc() {
    // Setup structures
    characterSet = make(map[u16]^Character, 0xFFFF)
    //defer delete(characterSet)

    opt: Options
    style : flags.Parsing_Style = .Odin

    flags.parse_or_exit(&opt, os.args, style)

    if opt.style_cutoff == 0 {
        fmt.println("No style cutoff given, using 255")
    } else {
        styleCutoff = opt.style_cutoff
    }

    // Read file line by line and parse bdf file
    data, err := os.read_entire_file_from_file(opt.input_file, context.allocator)
    defer delete(data)
    if err != nil {
        fmt.eprintfln("Could not read from input file: %s", err)
        return
    }

    it := string(data)
    for line in strings.split_lines_iterator(&it) {
        parts, err_split := strings.split(line, " ")

        // Perform State-Switch logic
        switch parts[0] {
            case "ENDCHAR": fallthrough
            case "ENDPROPERTIES":
                currentState = .NONE
                continue
            case "STARTPROPERTIES":
                currentState = .PROPERTIES
                continue
            case "STARTCHAR":
                codepoint, subOK := strings.substring(parts[1], len(parts[1]) - 4, len(parts[1]))
                //defer delete(codepoint)
                if !subOK {
                    fmt.eprintfln("Could not parse codepoint %s... could not get hex-substring", parts[1])
                    continue
                }
                codepoint_num, convOK := strconv.parse_uint(codepoint, 16)
                if !convOK {
                    fmt.eprintfln("Could not parse codepoint %s... could not convert to hexadecimal number", codepoint)
                    continue
                }

                // Make new Character
                char, err_alloc := new(Character)
                if err_alloc != nil {
                    fmt.eprintfln("Could not parse codepoint %s... %s", codepoint, err_alloc)
                    continue
                }
                characterSet[u16(codepoint_num)] = char
                currentCharacter = char
                char.codepoint = u16(codepoint_num)
                char.underline_offset = underlinePosition

                // APPLY Strike through flag for all characters (can be changed if required)
                char.flags += { .STRIKE }
                if codepoint_num <= 255 {
                    // Only allow Latin characters for Bold and Italic, to ensure
                    char.flags += { .BOLD, .ITALIC }
                }

                currentState = .CHARACTER
                continue
            case "BITMAP":
                if currentState != .CHARACTER {
                    fmt.eprintfln("Lone BTIMAP marker? %s", line)
                    continue
                }
                currentState = .BITMAP
                continue
        }

        // Perform parsing logic
        switch currentState {
            case .NONE:
                continue
            case .PROPERTIES:
                parseProperty(line, parts)
                continue 
            case .CHARACTER:
                ok := parseCharacter(line, parts, currentCharacter)
                if !ok {
                    // Abort parse and delete character
                    characterSet[currentCharacter.codepoint] = nil
                    delete_character(currentCharacter)
                    currentCharacter = nil
                    currentState = .NONE
                    fmt.eprintfln("Something went wrong during character creation %s", line)
                }
                continue 
            case .BITMAP:
                parseBitmap(line, parts, currentCharacter)
                continue
        }
    }

    writeCharactersToFile(opt.output_file)
}

writeCharactersToFile :: proc(
    file: ^os.File
) {
    headerSize : u32 = 0xFFFF * 3 + 3// 3 bytes per header entry -> 24bit = 16M address space
    currentOffset : u32 = headerSize
    defaultCharOffset: u32 = 0

    charNum := 0

    for codepoint: u32 = 0x0000; codepoint <= 0xFFFF; codepoint += 1 {
        if characterSet[u16(codepoint)] == nil {
            // Defer for later, when we have written our default char
            continue
        }

        //fmt.printfln("Writing character: %d", codepoint)
        char: ^Character = characterSet[u16(codepoint)]

        if char.dwidth != char.width do fmt.printfln("Mismatch in dwidth")

        if u16(codepoint) == defaultChar do defaultCharOffset = currentOffset

        bytes24 := [3]u8{
            u8((currentOffset >> 0) & 0xFF),   // Byte 0 (LSB)
            u8((currentOffset >> 8) & 0xFF),   // Byte 1
            u8((currentOffset >> 16) & 0xFF),  // Byte 2 (MSB)
        }
        os.write_at(file, bytes24[:], i64(codepoint * 3))
        // Modify width and height to fit into ranges
        char.width -= 1
        char.height -= 1

        // Write actual character Data
        wh_byte: u8 = ((char.width & 0x0F) << 4) | (char.height & 0x0F)
        off_byte: u8 = u8(((char.offX & 0x0F) << 4) | (char.offY & 0x0F))
        underline_byte: u8 = transmute(u8)char.underline_offset
        os.write_at(file, {wh_byte, off_byte, underline_byte, char.dwidth }, i64(currentOffset))
        currentOffset += 4
        os.write_at(file, char.bitmap, i64(currentOffset))
        currentOffset += u32(len(char.bitmap))
        charNum += 1
    }

    fmt.printfln("Finished writing %d characters", charNum)
    charNum = 0

    for codepoint: u32 = 0x0000; codepoint <= 0xFFFF; codepoint += 1 {
        if characterSet[u16(codepoint)] != nil {
            //delete_character(characterSet[codepoint])
            continue
        }
        // Found non-existant character, point to default
        bytes24 := [3]u8{
            u8((defaultCharOffset >> 0) & 0xFF),   // Byte 0 (LSB)
            u8((defaultCharOffset >> 8) & 0xFF),   // Byte 1
            u8((defaultCharOffset >> 16) & 0xFF),  // Byte 2 (MSB)
        }
        os.write_at(file, bytes24[:], i64(codepoint * 3))
        //fmt.printfln("Codepoint %d is nil, replacing with default: %d", codepoint, defaultChar)
        charNum += 1
    }

    fmt.printfln("Finished writing %d characters to default", charNum)
    os.close(file)
}

parseProperty :: proc(
    line: string,
    parts: []string
) {
    switch parts[0] {
        case "UNDERLINE_POSITION":
            pos, ok := strconv.parse_int(parts[1])
            if ok do underlinePosition = i8(pos)
            break 
        case "DEFAULT_CHAR":
            char, ok := strconv.parse_uint(parts[1])
            if ok do defaultChar = u16(char)
            break 
    }
}

parseCharacter :: proc(
    line: string,
    parts: []string,
    char: ^Character
) -> (ok: bool) {
    if parts[0] == "DWIDTH" {
        dwidth, ok := strconv.parse_uint(parts[1])
        char.dwidth = u8(dwidth)
        return true
    }

    if parts[0] != "BBX" {
        return true
    }
    w, ok_w := strconv.parse_uint(parts[1])
    if !ok_w do return false
    h, ok_h := strconv.parse_uint(parts[2])
    if !ok_h do return false
    offX, ok_ox := strconv.parse_int(parts[3])
    if !ok_ox do return false
    offY, ok_oy := strconv.parse_int(parts[4])
    if !ok_oy do return false

    char.width = u8(w)
    char.height = u8(h)
    char.offX = i8(offX)
    char.offY = i8(offY)

    char.bitmap = make([]u8, (w * h) / 8)
    char.currentBitmapIndex = 0

    return true
}

parseBitmap :: proc(
    line: string,
    parts: []string,
    char: ^Character
) {
    if char == nil {
        fmt.eprintfln("Character %s is nil ???", line)
        return
    }

    if char.currentBitmapIndex >= len(char.bitmap) {
        fmt.eprintfln("ERR: Bitmap overrun at %d out of %d bytes for character %d", char.currentBitmapIndex, len(char.bitmap), char.codepoint)
        return 
    }

    // Split line into "hex bytes"
    numOfBytes := u8(len(line) / 2);
    if numOfBytes * 8 != char.width {
        fmt.eprintfln("Mismatch in number of bytes: %d expected, %d found for character %d", numOfBytes, char.width / 8, char.codepoint)
    }

    // Read in the bitmap
    for i: u8 = 0; i < (char.width / 8); i += 1 {
        byteStr, ok := strings.substring(line, int(i*2), int(i*2+2))
        if !ok do continue

        byteNum, ok_num := strconv.parse_uint(byteStr, 16)
        if !ok_num do continue
        char.bitmap[char.currentBitmapIndex] = u8(byteNum)
        char.currentBitmapIndex += 1
    }
}

delete_character :: proc(
    char: ^Character
) {
    if char.width != 0 && char.height != 0 do delete(char.bitmap)
    free(char)
}