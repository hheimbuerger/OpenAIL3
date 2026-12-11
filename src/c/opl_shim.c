/* A thin C interface to Nuked OPL3 so that Zig sees an opaque handle and no struct layouts. */
#include <stdint.h>
#include <stdlib.h>
#include "opl3.h"

void *openail3_opl_create(uint32_t samplerate) {
    opl3_chip *chip = (opl3_chip *)calloc(1, sizeof(opl3_chip));
    if (chip) OPL3_Reset(chip, samplerate);
    return chip;
}

void openail3_opl_destroy(void *chip) { free(chip); }

void openail3_opl_reset(void *chip, uint32_t samplerate) { OPL3_Reset((opl3_chip *)chip, samplerate); }

/* reg: 0x000..0x0FF for the first register set, 0x100..0x1FF for the second (OPL3). */
void openail3_opl_write(void *chip, uint16_t reg, uint8_t v) { OPL3_WriteReg((opl3_chip *)chip, reg, v); }

/* Renders `frames` stereo frames (interleaved 16-bit) at the chip's output sample rate. */
void openail3_opl_generate(void *chip, int16_t *out, uint32_t frames) { OPL3_GenerateStream((opl3_chip *)chip, out, frames); }
